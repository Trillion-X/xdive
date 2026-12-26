use super::look::{self, Fence, Running};
use super::{Pipes, Program, MARK};
use crate::lock;
use portable_pty::PtyPair;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::fs::OpenOptions;
use std::io;
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::process::CommandExt;
use std::process::{Child, Command};
use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// How long a search tries again when nothing changes, before it says what is left. The door's own thread then goes on.
const PATIENCE: Duration = Duration::from_millis(500);
/// How long a stop waits until all inside the fences stand still. One that hangs on a disk doesn't.
const FREEZING: Duration = Duration::from_millis(200);
/// How long the search of a stop goes on when each look finds as many new ones as the last. While it finds fewer it goes on
/// for as long as that takes, because the next search begins anew: with very many programs one look alone can take longer
/// than this. Whoever stops doesn't wait for it.
const LONGEST: Duration = Duration::from_secs(10);

pub(crate) struct Holder {
    fences: Option<look::Fences>,
}

pub(crate) struct Family {
    /// The first program. It is not reaped while any other of the family runs, so its number, which is also the
    /// number of the group, can't come to mean a stranger.
    root: i32,
    mark: String,
    kid: Mutex<Option<Child>>,
    /// The first program has ended by itself or was ended.
    finished: AtomicBool,
    fence: Option<Fence>,
    /// When the first program was born. All others of the family are younger.
    born: u64,
    /// When each one ever seen was born, to know them again after their parents went, and the children of those that went.
    known: Mutex<HashSet<u64>>,
}

impl Holder {
    /// `mark` is for trying out what the system allows.
    pub fn new(mark: &str) -> Self {
        Self { fences: look::Fences::find(mark) }
    }

    /// What holds a family together here, for the owner to read.
    pub fn how(&self) -> &'static str {
        if self.fences.is_some() { look::Fence::HOW } else { "process group" }
    }

    pub fn plain(&self, mut command: Command, mark: &str) -> io::Result<(Family, Pipes)> {
        command.process_group(0);
        self.start(command, mark)
    }

    /// `portable-pty` could start it too, but goes to the home folder when the one asked for is gone.
    pub fn terminal(&self, mut command: Command, mark: &str, screen: &PtyPair) -> io::Result<Family> {
        let name = screen.master.tty_name().ok_or_else(|| io::Error::other("it has no name"))?;
        let end = OpenOptions::new().read(true).write(true).custom_flags(libc::O_NOCTTY).open(name)?;
        command.stdin(end.try_clone()?).stdout(end.try_clone()?).stderr(end);
        // Safe: between fork and exec it only makes two system calls. The terminal becomes that of a new session.
        unsafe {
            command.pre_exec(|| match libc::setsid() != -1 && libc::ioctl(0, libc::TIOCSCTTY as _, 0) != -1 {
                true => Ok(()),
                false => Err(io::Error::last_os_error()),
            })
        };
        Ok(self.start(command, mark)?.0)
    }

    fn start(&self, mut command: Command, mark: &str) -> io::Result<(Family, Pipes)> {
        let fence = self.fences.as_ref().map(|fences| fences.make(mark)).transpose()?;
        command.env(MARK, mark);
        look::hold_nothing(&mut command);
        if let Some(fence) = &fence {
            fence.hold(&mut command)?;
        }
        let mut child = command.spawn()?;
        let pipes = Pipes::of(&mut child);
        Ok((Family::new(child, mark, fence), pipes))
    }
}

/// Who was found of each family.
struct Found {
    here: Vec<Vec<Running>>,
    /// Somebody new was found in the last look, or still moved before it, so there can be more.
    grows: Vec<bool>,
    /// The last look missed nobody.
    sure: bool,
    /// The system lets us end none of those who are here.
    refused: bool,
}

impl Family {
    fn new(kid: Child, mark: &str, fence: Option<Fence>) -> Self {
        let root = kid.id() as i32;
        let born = look::born(root).unwrap_or(0);
        Self {
            root,
            mark: mark.into(),
            kid: Mutex::new(Some(kid)),
            finished: AtomicBool::new(false),
            fence,
            born,
            known: Mutex::new([born].into()),
        }
    }

    /// Waits for the first program to end and says how it did. It stays known to the system until `settle`.
    pub fn wait(&self) -> Value {
        let mut how: libc::siginfo_t = unsafe { std::mem::zeroed() };
        let ended = loop {
            // Safe: `how` is ours, and the number is of our own child, which nobody reaps before `finished`.
            let done = unsafe { libc::waitid(libc::P_PID, self.root as libc::id_t, &mut how, libc::WEXITED | libc::WNOWAIT) };
            if done == 0 {
                break true;
            }
            if io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
                break false;
            }
        };
        self.finished.store(true, SeqCst);
        // Safe: waitid filled it in for an ended child.
        let status = unsafe { how.si_status() };
        match how.si_code {
            _ if !ended => json!({"exit": null}),
            libc::CLD_EXITED => json!({"exit": status}),
            _ => json!({"exit": null, "signal": status}),
        }
    }

    /// Lets go of a family of which nobody is left. Call it only when `seen` found nobody.
    pub fn settle(&self) -> bool {
        if !self.finished.load(SeqCst) {
            return false;
        }
        if let Some(mut kid) = lock(&self.kid).take() {
            let _ = kid.wait();
        }
        true
    }

    /// Ends every one of these at once, and says for each what is still there. First all are held still, and only then
    /// ended: one that ends lets go of its pipes, which can be what makes the next one act. It also takes along whose child
    /// another was, and it makes room for more of a storm.
    pub fn end(families: &[&Self]) -> Vec<Vec<Program>> {
        let fences = || families.iter().filter_map(|family| family.fence.as_ref());
        families.iter().for_each(|family| family.signal(libc::SIGSTOP));
        fences().for_each(Fence::freeze);
        let until = Instant::now() + FREEZING;
        while !fences().all(Fence::frozen) && Instant::now() < until {
            std::thread::sleep(Duration::from_millis(1));
        }
        fences().for_each(Fence::end);
        let mut found = Self::find(families, true);
        fences().for_each(Fence::thaw);
        let until = Instant::now() + PATIENCE;
        while !(found.sure && found.refused) && Instant::now() < until {
            std::thread::sleep(Duration::from_millis(1));
            found = Self::find(families, true);
        }
        Self::names(found)
    }

    pub fn seen(families: &[&Self]) -> Vec<Vec<Program>> {
        Self::names(Self::find(families, false))
    }

    /// To the first program's group.
    fn signal(&self, signal: i32) {
        let kid = lock(&self.kid);
        if kid.is_some() {
            // Safe: only a signal. The first program is not reaped yet, so the group is still this family's.
            unsafe { libc::killpg(self.root, signal) };
        }
    }

    fn names(found: Found) -> Vec<Vec<Program>> {
        let name = |running: Running| Program { pid: running.pid as u32, name: look::name(running.pid) };
        // Not found in time is never taken for nobody.
        let unknown = (!found.sure).then(|| Program { pid: 0, name: "maybe more: programs start faster than they can be looked at".into() });
        found.here.into_iter().map(|here| here.into_iter().map(name).chain(unknown.clone()).collect()).collect()
    }

    /// Everything running that shows it belongs to one of these: inside its fence, in its group or its terminal's
    /// session, carrying its mark, or started by one that does. `end`: each is held still as soon as it is found, so
    /// that it starts nobody more, and a family is ended as soon as a look found nobody new of it.
    fn find(families: &[&Self], end: bool) -> Found {
        let begun = Instant::now();
        let longest = if end { LONGEST } else { PATIENCE };
        let all = || families.iter().enumerate();
        let mut search = Search {
            families,
            end,
            roots: all().map(|(at, family)| (family.root, at)).collect(),
            fenced: HashMap::new(),
            inside: HashMap::new(),
            moving: Vec::new(),
            born: all().flat_map(|(at, family)| lock(&family.known).iter().map(|born| (*born, at)).collect::<Vec<_>>()).collect(),
            found: Found { here: vec![Vec::new(); families.len()], grows: vec![false; families.len()], sure: families.is_empty(), refused: true },
        };
        let oldest = families.iter().map(|family| family.born).min().unwrap_or(0);
        let marks: HashMap<&str, usize> = all().map(|(at, family)| (&*family.mark, at)).collect();
        let fenced = || all().flat_map(|(at, family)| family.fence.iter().flat_map(|fence| fence.inside()).map(move |pid| (pid, at)));
        let (mut asked, mut others) = (HashSet::new(), Vec::new());
        // The system first lists programs and then tells about each. One that starts another and ends in between would
        // hide it, so it is asked again until a look missed nobody and found nobody new.
        let (mut last, mut fewer) = (usize::MAX, end);
        while !search.found.sure && (fewer || begun.elapsed() < longest) {
            let known = search.inside.len();
            // One that was told to stand still can be in the middle of starting another. Only once it stands is there no more.
            // They are told each time: a Mac forgets it of a program that is just becoming another.
            // Safe: only a signal, to a program that was just seen to be of the family.
            search.moving.retain(|(pid, _)| !look::still(*pid) && unsafe { libc::kill(*pid, libc::SIGSTOP) } == 0);
            search.found.grows.fill(false);
            search.fenced = fenced().collect();
            let mut missed = false;
            for pid in look::pids().into_iter().filter(|pid| *pid > 1) {
                if !end && begun.elapsed() > longest {
                    missed = true;
                    break;
                }
                if !asked.insert(pid) {
                    continue;
                }
                match look::one(pid) {
                    None => missed = true,
                    Some(running) if look::before(&running, oldest) || search.take(running, None) => {}
                    Some(running) => match look::mark(pid) {
                        // Never taken for a stranger: it is asked again.
                        None => {
                            asked.remove(&pid);
                            // One whose parent is there is known by that one.
                            missed |= look::orphan(&running);
                        }
                        Some(mark) => {
                            let mark = mark.and_then(|mark| marks.get(&*mark).copied());
                            // Gone since, so its mark can't be trusted, and it can have started another first.
                            missed |= mark.is_none() && look::ending(pid);
                            others.push((running, mark));
                        }
                    },
                }
            }
            // Now that more are known, some of the others are too.
            while {
                let before = others.len();
                others.retain(|(running, mark)| !search.take(*running, *mark));
                others.len() < before
            } {}
            let new = search.found.grows.contains(&true);
            let found = search.inside.len() - known;
            (fewer, last) = (end && found < last, found);
            search.found.sure = !missed && search.moving.is_empty() && !new;
            // One that hangs on a disk stands still for nobody, and must not keep the others from being ended.
            let moving = search.moving.iter().filter(|(pid, _)| !look::deaf(*pid));
            moving.for_each(|(_, at)| search.found.grows[*at] = true);
            if end {
                search.found.refused = search.end_the_quiet();
            }
            if !new && begun.elapsed() > PATIENCE {
                break;
            }
        }
        // Whoever is in the fence runs, even when the system tells nothing else about it.
        for (pid, at) in fenced().filter(|(pid, _)| !search.inside.contains_key(pid)) {
            search.found.here[at].push(Running { pid, parent: 0, group: 0, session: 0, born: 0, born_of: None });
        }
        search.found
    }
}

/// One search for all who belong to these families, each known by its place in the list.
struct Search<'a> {
    families: &'a [&'a Family],
    end: bool,
    roots: HashMap<i32, usize>,
    fenced: HashMap<i32, usize>,
    /// Who was found, by number and by when they were born.
    inside: HashMap<i32, usize>,
    born: HashMap<u64, usize>,
    /// Who was told to stand still and doesn't yet.
    moving: Vec<(i32, usize)>,
    found: Found,
}

impl Search<'_> {
    /// One that still grows is only held for now. True: the system refused every time.
    fn end_the_quiet(&self) -> bool {
        let mut refused = true;
        for (at, family) in self.families.iter().enumerate().filter(|(at, _)| !self.found.grows[*at]) {
            family.signal(libc::SIGKILL);
            for running in &self.found.here[at] {
                // Safe: only a signal, to a program that was just seen to be of the family.
                let failed = unsafe { libc::kill(running.pid, libc::SIGKILL) } != 0;
                refused &= failed && io::Error::last_os_error().raw_os_error() == Some(libc::EPERM);
            }
        }
        refused
    }

    /// False: it doesn't show that it belongs to any of them.
    fn take(&mut self, running: Running, mark: Option<usize>) -> bool {
        let of = |known: &HashMap<i32, usize>, pid: i32| known.get(&pid).copied();
        let whose = of(&self.fenced, running.pid)
            .or(of(&self.roots, running.group))
            .or(of(&self.roots, running.session))
            .or(of(&self.inside, running.parent))
            .or(self.born.get(&running.born).copied())
            .or(running.born_of.and_then(|parent| self.born.get(&parent).copied()))
            // Anybody can write a mark into the surroundings of somebody else's program. So it only counts for one that
            // lost its parent, which is what running away takes.
            .or(mark.filter(|_| look::orphan(&running)));
        let Some(at) = whose else { return false };
        // Safe: only a signal, to a program that was just seen to be of the family.
        if self.end && unsafe { libc::kill(running.pid, libc::SIGSTOP) } == 0 {
            self.moving.push((running.pid, at));
        }
        self.inside.insert(running.pid, at);
        self.born.insert(running.born, at);
        lock(&self.families[at].known).insert(running.born);
        self.found.here[at].push(running);
        self.found.grows[at] = true;
        true
    }
}

#[cfg(test)]
mod tests {
    use super::look;
    use std::os::unix::process::CommandExt;
    use std::process::{Command, Stdio};
    use std::time::{Duration, Instant};

    /// Else a program that ends at once would count as born before all others, and each scan would look at everything.
    #[test]
    fn it_is_known_when_a_program_was_born_after_it_ended() {
        let mut child = Command::new("true").spawn().unwrap();
        let pid = child.id() as i32;
        let since = Instant::now();
        while look::one(pid).is_some() {
            assert!(since.elapsed() < Duration::from_secs(10));
            std::thread::sleep(Duration::from_millis(1));
        }
        assert!(look::born(pid).is_some_and(|born| born > 0));
        child.wait().unwrap();
        assert_eq!(look::born(pid), None);
    }

    /// Run by the test below as a program of its own: becomes itself again, without pause.
    #[test]
    #[ignore]
    fn becomes() {
        let Ok(until) = std::env::var("BECOMES_UNTIL") else { return };
        if std::time::SystemTime::UNIX_EPOCH.elapsed().unwrap().as_secs() < until.parse().unwrap() {
            panic!("{}", again().exec());
        }
    }

    fn again() -> Command {
        let mut again = Command::new(std::env::current_exe().unwrap());
        let name = concat!(module_path!(), "::becomes").split_once("::").unwrap().1; // without the crate's own name
        again.args([name, "--exact", "--ignored"]).stdout(Stdio::null()).stderr(Stdio::null());
        again
    }

    /// Looks at eight programs that become others without pause, for six seconds, and on a busy computer until it was enough.
    fn while_they_become(mut look_at: impl FnMut(i32) -> bool) {
        let end = std::time::SystemTime::UNIX_EPOCH.elapsed().unwrap().as_secs() + 120;
        let start = |n: i32| {
            // A test is a second thread. A shell has only its first one, but a Mac shows nobody its surroundings.
            let mut command = again();
            if cfg!(target_os = "linux") && n % 2 == 0 {
                command = Command::new("sh");
                command.args(["-c", "eval \"$AGAIN\""]).env("AGAIN", "export N=$((N + 1)); [ $N -gt 200000 ] || exec sh -c \"$AGAIN\"");
            }
            command.env(super::super::MARK, "a mark").env("BECOMES_UNTIL", end.to_string()).spawn().unwrap()
        };
        let mut all: Vec<_> = (0..8).map(start).collect();
        let (since, mut enough) = (Instant::now(), false);
        while since.elapsed() < Duration::from_secs(6) || !enough && since.elapsed() < Duration::from_secs(60) {
            all.iter().for_each(|child| enough = look_at(child.id() as i32));
        }
        let ended = all.iter_mut().map(|child| child.try_wait()).filter(|how| !matches!(how, Ok(None))).count();
        all.iter_mut().for_each(|child| drop((child.kill(), child.wait())));
        assert_eq!(ended, 0, "they have to run all the time");
        assert!(enough);
    }

    #[test]
    fn one_that_is_becoming_another_is_never_said_to_have_no_mark() {
        let (mut looks, mut unsure, mut none) = (0, 0, 0);
        while_they_become(|pid| {
            looks += 1;
            match look::mark(pid) {
                None => unsure += 1,
                Some(mark) => none += u32::from(mark.as_deref() != Some("a mark")),
            }
            unsure > 0
        });
        println!("{looks} looks, {unsure} could not tell yet, {none} said it has none");
        assert_eq!(none, 0);
    }

    /// Else a stop would leave it out, or not wait for it.
    #[test]
    fn one_that_is_becoming_another_has_not_ended_and_does_not_stand_still() {
        let (mut looks, mut ended, mut still) = (0, 0, 0);
        while_they_become(|pid| {
            looks += 1;
            ended += u32::from(look::one(pid).is_none());
            still += u32::from(look::still(pid));
            true
        });
        println!("{looks} looks, {ended} said it ended, {still} said it stands still");
        assert_eq!((ended, still), (0, 0));
    }
}
