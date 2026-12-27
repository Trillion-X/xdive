use crate::family::{Family, Holder};
#[cfg(windows)]
use crate::family::WinPty;
use crate::{lock, Ask, Can, Hand, Left, Out, Touches, Work, PIECE};
#[cfg(unix)]
use portable_pty::{native_pty_system, MasterPty, PtySize, SlavePty};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::ffi::OsString;
use std::io::{ErrorKind, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{SystemTime, UNIX_EPOCH};

#[cfg(unix)]
const SHELL: [&str; 2] = ["/bin/sh", "-c"];
#[cfg(windows)]
const SHELL: [&str; 3] = ["powershell", "-NoProfile", "-Command"];

/// Runs programs, plain or in a live terminal.
pub struct Programs {
    env: BTreeMap<OsString, OsString>,
    folder: PathBuf,
    holder: Holder,
    live: Mutex<Vec<Arc<Live>>>,
}

/// A program that was started, kept until nothing of its family is left.
struct Live {
    work: Arc<Work>,
    family: Family,
    screen: Mutex<Option<Screen>>,
}

#[cfg(unix)]
type Screen = Box<dyn MasterPty + Send>;
#[cfg(windows)]
type Screen = WinPty;

#[cfg(unix)]
type Slave = Box<dyn SlavePty + Send>;
#[cfg(windows)]
type Slave = ();

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Run {
    program: String,
    #[serde(default)]
    args: Vec<String>,
    folder: Option<String>,
    #[serde(default)]
    input: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Terminal {
    program: String,
    #[serde(default)]
    args: Vec<String>,
    folder: Option<String>,
    rows: u16,
    columns: u16,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Type {
    ask: u64,
    #[serde(default)]
    text: String,
    #[serde(default)]
    end: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Resize {
    ask: u64,
    rows: u16,
    columns: u16,
}

#[cfg(unix)]
fn size(rows: u16, columns: u16) -> PtySize {
    PtySize { rows, cols: columns, pixel_width: 0, pixel_height: 0 }
}

/// Never the same twice, also not after a restart or in a second door of this service, so nothing is taken for
/// something else.
fn mark() -> String {
    static COUNT: AtomicU64 = AtomicU64::new(1);
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos();
    format!("{}-{now}-{}", std::process::id(), COUNT.fetch_add(1, SeqCst))
}

type Reader = (&'static str, Box<dyn Read + Send>);
type Writer = Box<dyn Write + Send>;

impl Programs {
    /// `env` is everything a guest's program gets to see of this service's surroundings; nothing is added to it but
    /// a mark, and in a terminal its kind. `folder` is where a program starts when the ask names none.
    pub fn new(env: impl IntoIterator<Item = (OsString, OsString)>, folder: PathBuf) -> Self {
        Self { env: env.into_iter().collect(), folder, holder: Holder::new(&mark()), live: Mutex::default() }
    }

    /// Where a program is to start: its real path, through every link.
    fn folder(&self, asked: Option<&str>) -> Result<String, Out> {
        let folder = asked.map_or(&*self.folder, Path::new);
        let real = std::fs::canonicalize(folder).ok().filter(|real| folder.is_absolute() && real.is_dir());
        let real = real.ok_or_else(|| Out::Failed(format!("There is no folder {}. Give its full path.", folder.display())))?;
        let name = real.to_str().ok_or_else(|| Out::Failed("Its real name is not text.".into()))?;
        // Windows' own long form of a path, which many programs can't start in.
        Ok(name.strip_prefix(r"\\?\").filter(|rest| !rest.starts_with("UNC")).unwrap_or(name).into())
    }

    /// Starts in the folder the rules were told, or not at all.
    fn command(&self, program: &str, args: Vec<String>, touches: &Value) -> Result<Command, Out> {
        let told = touches["folder"].as_str().unwrap_or_default();
        if self.folder(Some(told))? != told {
            return Err(Out::Failed(format!("{told} leads somewhere else now. Nothing was started.")));
        }
        let mut command = Command::new(program);
        command.args(args).current_dir(told).env_clear().envs(&self.env);
        Ok(command)
    }

    fn keep(&self, work: &Arc<Work>, family: Family, screen: Option<Screen>) -> Arc<Live> {
        let live = Arc::new(Live { work: work.clone(), family, screen: Mutex::new(screen) });
        lock(&self.live).push(live.clone());
        live
    }

    fn run(&self, ask: &Ask, touches: &Value, work: &Arc<Work>) -> Result<Value, Out> {
        let Run { program, args, input, .. } = ask.read()?;
        let (live, pipes) = work.step(|| {
            let mut command = self.command(&program, args, touches)?;
            command.stdin(if input { Stdio::piped() } else { Stdio::null() }).stdout(Stdio::piped()).stderr(Stdio::piped());
            let (family, pipes) = self.holder.plain(command, &mark()).map_err(|e| not_started(&program, &e))?;
            Ok((self.keep(work, family, None), pipes))
        })?;
        let writer = pipes.input.map(|to| Box::new(to) as Writer);
        let output = pipes.output.map(|from| ("output", Box::new(from) as Box<dyn Read + Send>));
        let errors = pipes.errors.map(|from| ("errors", Box::new(from) as Box<dyn Read + Send>));
        self.follow(&live, writer, output.into_iter().chain(errors).collect(), None)
    }

    fn terminal(&self, ask: &Ask, touches: &Value, work: &Arc<Work>) -> Result<Value, Out> {
        let Terminal { program, args, rows, columns, .. } = ask.read()?;
        #[cfg(unix)]
        {
            let screen = native_pty_system().openpty(size(rows, columns)).map_err(no_terminal)?;
            let reader = screen.master.try_clone_reader().map_err(no_terminal)?;
            let writer = writer(&*screen.master).map_err(no_terminal)?;
            let (live, slave) = work.step(|| {
                let mut command = self.command(&program, args, touches)?;
                command.env("TERM", "xterm-256color");
                let family = self.holder.terminal(command, &mark(), &screen).map_err(|e| not_started(&program, &e))?;
                Ok((self.keep(work, family, Some(screen.master)), screen.slave))
            })?;
            return self.follow(&live, Some(writer), vec![("output", reader)], Some(slave));
        }
        #[cfg(windows)]
        {
            let (live, reader, writer) = work.step(|| {
                let mut command = self.command(&program, args, touches)?;
                command.env("TERM", "xterm-256color");
                let term = self.holder.terminal_win(command, &mark(), rows, columns).map_err(|e| not_started(&program, &e))?;
                Ok((self.keep(work, term.family, Some(term.screen)), term.reader, term.writer))
            })?;
            return self.follow(&live, Some(writer), vec![("output", reader)], Some(()));
        }
    }

    /// Carries what goes in and comes out until the program has ended and everything it wrote is handed over.
    fn follow(&self, live: &Arc<Live>, writer: Option<Writer>, readers: Vec<Reader>, slave: Option<Slave>) -> Result<Value, Out> {
        let work = &live.work;
        let terminal = slave.is_some();
        let begin = |act: Box<dyn FnOnce() -> Option<Writer> + Send>| {
            thread::Builder::new().spawn(act).map_err(|e| {
                Family::end(&[&live.family]);
                live.family.wait();
                self.settle();
                Out::Failed(format!("This computer is too busy: {e}"))
            })
        };
        let mut typing = None;
        match writer {
            Some(writer) => {
                let work = work.clone();
                typing = Some(begin(Box::new(move || write_all(&work, writer, terminal)))?);
            }
            None => work.takes_nothing(),
        }
        let mut reading = Vec::new();
        for (name, from) in readers {
            let work = work.clone();
            reading.push(begin(Box::new(move || read_all(&work, name, from)))?);
        }
        let how = live.family.wait();
        // After a stop this still holds its input open. The end of input can be what makes a program act.
        drop(typing);
        // Not sooner: when an ending program is the last to let go of a terminal, a Mac can throw away what is unread.
        // Not later: while this end is open, reading never comes to an end.
        #[cfg(unix)]
        drop(slave);
        #[cfg(windows)]
        let _ = slave;
        // Said now, because something it started may hold the output open for a long time yet.
        let _ = work.say(Out::Words(how.clone()));
        // On Windows reading only ends once this is gone.
        let screen = lock(&live.screen).take();
        // Not while it is locked: before Windows 11 24H2 this waits until all is read.
        drop(screen);
        self.settle();
        for reader in reading {
            let _ = reader.join();
        }
        self.settle();
        work.go_on()?;
        Ok(how)
    }

    /// Forgets the families of which nobody is left.
    fn settle(&self) {
        let all = lock(&self.live).clone();
        self.forget(&all, &Family::seen(&families(&all)));
    }

    fn forget(&self, those: &[Arc<Live>], seen: &[Vec<crate::family::Program>]) {
        for (live, seen) in those.iter().zip(seen) {
            if seen.is_empty() && live.family.settle() {
                lock(&self.live).retain(|other| !Arc::ptr_eq(other, live));
            }
        }
    }

    fn type_into(&self, ask: &Ask, work: &Work) -> Result<Value, Out> {
        let Type { ask: number, text, end } = ask.read()?;
        let into = work.other(number)?;
        if !text.is_empty() {
            into.feed(text.into_bytes(), false).map_err(Out::Failed)?;
        }
        if end {
            into.takes_nothing();
        }
        Ok(Value::Null)
    }

    fn resize(&self, ask: &Ask, work: &Work) -> Result<Value, Out> {
        let Resize { ask: number, rows, columns } = ask.read()?;
        let of = work.other(number)?;
        let live = lock(&self.live).iter().find(|live| Arc::ptr_eq(&live.work, &of)).cloned();
        let screen = live.as_ref().map(|live| lock(&live.screen));
        let screen = screen.as_ref().and_then(|screen| screen.as_ref());
        let screen = screen.ok_or_else(|| Out::Failed("That is not a live terminal, or not yet.".into()))?;
        #[cfg(unix)]
        screen.resize(size(rows, columns)).map_err(|e| Out::Failed(e.to_string()))?;
        #[cfg(windows)]
        screen.resize(rows, columns).map_err(|e| Out::Failed(e.to_string()))?;
        Ok(Value::Null)
    }
}

/// `portable-pty`'s own writer presses Enter when it is dropped, which is also when no more is typed. This one sends
/// nothing by itself.
#[cfg(unix)]
fn writer(master: &dyn MasterPty) -> std::io::Result<Writer> {
    use std::os::fd::BorrowedFd;
    let screen = master.as_raw_fd().ok_or_else(|| std::io::Error::other("it has no descriptor"))?;
    // Safe: the master is open for as long as this borrows it.
    let own = unsafe { BorrowedFd::borrow_raw(screen) }.try_clone_to_owned()?;
    Ok(Box::new(std::fs::File::from(own)))
}

fn families(live: &[Arc<Live>]) -> Vec<&Family> {
    live.iter().map(|live| &live.family).collect()
}

#[cfg(unix)]
fn no_terminal(why: impl std::fmt::Display) -> Out {
    Out::Failed(format!("This computer gave no terminal: {why}"))
}

fn not_started(program: &str, why: &std::io::Error) -> Out {
    Out::Failed(format!("{program} did not start: {why}"))
}

/// Control D, which is how the end of input is typed.
const END: &[u8] = b"\x04";

/// Gives back what it writes to when there was a stop, so that whoever joins this lets go of it.
fn write_all(work: &Work, mut to: Writer, terminal: bool) -> Option<Writer> {
    loop {
        let bytes = match work.next() {
            Ok(Some(bytes)) => bytes,
            Ok(None) => {
                if terminal {
                    let _ = to.write_all(END);
                }
                return None;
            }
            Err(_) => return Some(to),
        };
        // In small parts, so that little is on its way when a stop comes.
        for part in bytes.chunks(1_024) {
            if work.over() {
                return Some(to);
            }
            if to.write_all(part).and_then(|()| to.flush()).is_err() {
                work.takes_nothing();
                return None;
            }
        }
    }
}

/// Always to the end, also after a stop, for nobody. A program that loses its reader can go on with its next step before it
/// is ended. And on a Mac one can't end while its terminal holds something unread, not even when it is killed.
fn read_all(work: &Work, name: &'static str, mut from: Box<dyn Read + Send>) -> Option<Writer> {
    let mut piece = vec![0; PIECE];
    loop {
        match from.read(&mut piece) {
            Err(e) if e.kind() == ErrorKind::Interrupted => {}
            // A terminal whose programs are all gone answers with an error, not with an end.
            Ok(0) | Err(_) => return None,
            Ok(got) => drop(work.say(Out::Bytes(name, piece[..got].to_vec()))),
        }
    }
}

impl Hand for Programs {
    fn can(&self) -> Vec<Can> {
        let mut can: Vec<Can> = serde_json::from_str(include_str!("../read-data/programs.json")).expect("checked by the tests");
        let folder = Path::new(&self.folder).display().to_string();
        for action in can.iter_mut().filter(|action| !action.at_once) {
            action.here = json!({"a_line_of_shell": SHELL, "starts_in": folder, "stopped_as_a": self.holder.how()});
        }
        can
    }

    /// For typing: the program that will get it.
    fn touches(&self, ask: &Ask, work: &Work) -> Result<Touches, Out> {
        let into = |number, needs: &[&str]| {
            let into = work.other(number)?.touches().clone();
            if needs.iter().all(|part| into[part].is_null() || into[part] == false) {
                return Err(Out::Refused(format!("It was started without {}.", needs.join(" or "))));
            }
            Ok(json!({"ask": number, "into": into}).into())
        };
        match ask.action.as_str() {
            "run" => {
                let Run { program, args, folder, input } = ask.read()?;
                Ok(json!({"program": program, "args": args, "folder": self.folder(folder.as_deref())?, "input": input}).into())
            }
            "terminal" => {
                let Terminal { program, args, folder, rows, columns } = ask.read()?;
                Ok(json!({"program": program, "args": args, "folder": self.folder(folder.as_deref())?, "rows": rows, "columns": columns}).into())
            }
            "type" => into(ask.read::<Type>()?.ask, &["input", "rows"]),
            _ => into(ask.read::<Resize>()?.ask, &["rows"]),
        }
    }

    fn act(&self, ask: &Ask, touches: &Value, work: &Arc<Work>) -> Result<Value, Out> {
        match ask.action.as_str() {
            "run" => self.run(ask, touches, work),
            "terminal" => self.terminal(ask, touches, work),
            "type" => self.type_into(ask, work),
            _ => self.resize(ask, work),
        }
    }

    fn stop(&self) -> Vec<Left> {
        let over: Vec<_> = lock(&self.live).iter().filter(|live| live.work.over()).cloned().collect();
        self.say(&over, Family::end(&families(&over)))
    }

    fn left(&self) -> Vec<Left> {
        let all = lock(&self.live).clone();
        self.say(&all, Family::seen(&families(&all)))
    }
}

impl Programs {
    fn say(&self, those: &[Arc<Live>], seen: Vec<Vec<crate::family::Program>>) -> Vec<Left> {
        self.forget(those, &seen);
        let of = |(live, seen): (&Arc<Live>, Vec<crate::family::Program>)| {
            let work = live.work.clone();
            seen.into_iter().map(move |program| work.left(json!(program)))
        };
        those.iter().zip(seen).flat_map(of).collect()
    }
}
