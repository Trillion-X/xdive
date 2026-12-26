//! The rows, and the computer they are read on. A row says where to look, how to read it, and how one entry is taken
//! away. In every text of a row `{name}` stands for a fact, about this computer or about the entry.

use serde::Deserialize;
use std::collections::BTreeMap;
use std::io::{ErrorKind, Read as _};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc::channel;
use std::time::{Duration, Instant};

pub(super) type Facts = BTreeMap<String, String>;

/// The most a program may say. What launchd says about itself is 12 MB on a full Mac.
const MOST_SAID: u64 = 32 << 20;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Rows {
    pub rows: Vec<Row>,
    /// What no row can see, in words.
    pub cant_see: Vec<String>,
    /// Places the system asks the owner about when a program opens something in them, and what they are called. Nothing in
    /// them is touched. No words: this place inside one of them is open after all.
    #[serde(default)]
    pub closed: Vec<(String, String)>,
    /// How a row that `stops` ends something new.
    pub stop: Option<Stop>,
}

/// A row of the whole computer has `by_hand` and nothing that changes something: a test holds them to it.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Row {
    pub id: String,
    /// What a person calls this kind of thing.
    pub kind: String,
    pub read: Way,
    /// Programs that take one away and bring it back. Without it a file is moved away.
    pub take: Option<Take>,
    #[serde(default)]
    pub stops: bool,
    /// Told after every change.
    #[serde(default)]
    pub after: Vec<String>,
    /// We don't take these away. This says who can, and where.
    pub by_hand: Option<String>,
    /// What can still be going after one was taken away.
    pub goes_on: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub(super) enum Way {
    /// Every file is one entry.
    Files {
        folders: Vec<String>,
        /// Whole names, or with one `*`. If none has a `*`, the folder itself is never listed.
        only: Vec<String>,
        /// Folders inside it too.
        #[serde(default)]
        deep: bool,
        #[serde(default)]
        form: Form,
        /// A line that begins with this word brings in other files. Those are not read, and that is said.
        brings: Option<String>,
    },
    /// A program lists the entries.
    Said(Box<Said>),
    /// The Windows registry.
    Registry {
        keys: Vec<String>,
        /// Only these values. Empty: all of them.
        #[serde(default)]
        only: Vec<String>,
        /// The value and the number that turn off a key inside. Then every key inside that is on is one entry, made of the
        /// values in `only`. Otherwise every value is one.
        off: Option<(String, u32)>,
    },
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Form {
    /// A property list for launchd.
    Launchd,
    /// `Key=value` lines. These keys say what it runs.
    Keys(Vec<String>),
    #[default]
    Text,
}

#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub(super) struct Said {
    pub ask: Vec<String>,
    /// What the program says when there are none.
    pub none: String,
    /// All it says is one entry.
    pub whole: bool,
    /// Only what comes after this line. Where that part ends is not asked: a value with a line break could fake the end.
    pub part: Option<String>,
    /// The first line of an entry, in one of these forms. It has to give `{name}`. What stands before the first fact becomes
    /// `{in}`.
    pub each: Vec<String>,
    /// The last line of an entry. Without it, an entry goes on until the next.
    pub end: Option<String>,
    // The next three see only lines one step in, before the first list: what stands in a list is up to the program.
    /// For more facts. The first line that fits counts.
    pub more: Vec<String>,
    /// All of these must fit some line, or it is not listed.
    pub only: Vec<String>,
    /// Not listed when one of these fits the first line of its kind.
    pub never: Vec<String>,
    /// Lines after this one, up to a `}`, become `{list}`.
    pub list: Option<String>,
    /// `NAME => value` lines after this one become `{with}`, and only their names are shown.
    pub with: Option<String>,
    /// A program that gives the whole text of one entry.
    pub text: Vec<String>,
    /// The lines after the first are its text.
    pub text_follows: bool,
    /// `{text}` is written the way a shell would quote it.
    pub quoted: bool,
    /// What it runs. Without it, the end of its text.
    pub runs: String,
    /// What it runs, when that is on several lines: whatever stands in lines of these forms.
    pub every: Vec<String>,
    /// It is part of the entry with this label or path.
    pub of: Option<String>,
    /// It is only news when its `{state}` was this one, and no longer is.
    pub off: Option<String>,
    /// One with a line of these forms can't be taken away for certain. Then the words say what to do.
    pub unsure: Option<(Vec<String>, String)>,
    /// So does a name in letters that the program may have lost.
    pub lost: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Take {
    pub run: Vec<String>,
    /// `{text_file}` is a file with its text.
    pub back: Vec<String>,
    /// `back` puts an old one in the place of a new one by itself.
    #[serde(default)]
    pub replaces: bool,
}

/// For something new that is gone from the disk already, and may still run.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Stop {
    pub ask: Vec<String>,
    /// It is ended only when the answer has all of these lines: the system knows no other of that name, and nothing hangs
    /// on it.
    pub when: Vec<String>,
    pub run: Vec<String>,
    /// With one of these lines it doesn't run.
    pub over: Vec<String>,
}

/// The computer that is looked at. In a test, a pretend one: every full path in a row starts at `root`, and so does every
/// program that is run.
pub struct Here {
    pub root: PathBuf,
    /// `home`, `user`, `uid`, and on Windows its folders.
    pub facts: BTreeMap<String, String>,
    /// How long one look may take, all of it. Each row has a share of that.
    pub patience: Duration,
}

impl Here {
    pub fn this() -> Self {
        let env = |name: &str| std::env::var(name).ok().filter(|value| !value.is_empty());
        let mut facts = Facts::new();
        let mut know = |name: &str, value: Option<String>| value.map(|value| facts.insert(name.into(), value));
        #[allow(deprecated)] // It was wrong on old Windows versions of Rust only.
        know("home", std::env::home_dir().and_then(|home| home.to_str().map(Into::into)));
        know("user", env("USER").or_else(|| env("LOGNAME")).or_else(|| env("USERNAME")));
        #[cfg(unix)]
        {
            // Safe: it can't fail.
            let uid = unsafe { libc::getuid() };
            know("uid", Some(uid.to_string()));
            know("runtime", env("XDG_RUNTIME_DIR").or_else(|| Some(format!("/run/user/{uid}"))));
        }
        for (name, from) in [("appdata", "APPDATA"), ("programdata", "ProgramData"), ("windows", "SystemRoot")] {
            know(name, env(from));
        }
        // On a very busy Mac a look took 9 seconds.
        Self { root: if cfg!(windows) { PathBuf::new() } else { "/".into() }, facts, patience: Duration::from_secs(60) }
    }

    fn fact<'a>(&'a self, of: &'a Facts, name: &str) -> Result<&'a str, String> {
        of.get(name).or_else(|| self.facts.get(name)).map(String::as_str).ok_or_else(|| format!("it has no {name} that is known"))
    }

    /// Puts the facts in. What a fact says is never looked at again, so a name with `{home}` in it stays as it is.
    pub(super) fn fill(&self, form: &str, of: &Facts) -> Result<String, String> {
        let mut text = String::new();
        for (word, then) in pieces(form) {
            if !word.is_empty() {
                text += self.fact(of, word)?;
            }
            text += &then;
        }
        Ok(text)
    }

    /// Only facts about this computer. Others stay as words to be found.
    pub(super) fn known(&self, form: &str) -> String {
        self.facts.iter().fold(form.to_owned(), |form, (name, is)| form.replace(&format!("{{{name}}}"), is))
    }

    pub(super) fn path(&self, form: &str) -> Result<PathBuf, String> {
        let path = self.fill(form, &Facts::new())?;
        Ok(match form.strip_prefix('/') {
            Some(_) => self.root.join(&path[1..]),
            None if form == "~" || form.starts_with("~/") => Path::new(self.fact(&self.facts, "home")?).join(path[1..].trim_start_matches('/')),
            None => path.into(),
        })
    }

    /// The program and its words. `{list}` becomes as many as it has lines.
    pub(super) fn command(&self, form: &[String], of: &Facts) -> Result<Vec<String>, String> {
        let program = form.first().ok_or("no program is named")?;
        let mut words = vec![self.path(program)?.to_str().ok_or("its place is not text")?.to_owned()];
        for word in &form[1..] {
            match word.as_str() {
                "{list}" => words.extend(self.fact(of, "list")?.lines().map(Into::into)),
                word => words.push(self.fill(word, of)?),
            }
        }
        Ok(words)
    }

    /// Runs a program of the system, named by a row, never by what was found. None: it is not on this computer.
    /// No row may name one that asks the owner for something, not even for a list: `sfltool dumpbtm` puts a password box on
    /// the screen each time, and nobody knows it of `crontab -l` and `atq` on a Mac. A test holds the rows to it.
    pub(super) fn run(&self, words: &[String], until: Instant) -> Result<Option<Vec<u8>>, String> {
        let name = Path::new(&words[0]).file_name().unwrap_or_default().to_string_lossy().into_owned();
        let mut command = Command::new(&words[0]);
        command.args(&words[1..]).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
        // Without a black window that flashes up.
        #[cfg(windows)]
        std::os::windows::process::CommandExt::creation_flags(&mut command, 0x0800_0000);
        #[cfg(unix)]
        {
            let fact = |name| self.facts.get(name).map_or("", String::as_str);
            command.env_clear().env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin").env("LC_ALL", "C");
            command.env("HOME", fact("home")).env("USER", fact("user")).env("LOGNAME", fact("user")).env("XDG_RUNTIME_DIR", fact("runtime"));
        }
        let mut child = match command.spawn() {
            Ok(child) => child,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(format!("{name} could not be started: {e}")),
        };
        // Each on a thread of its own, so that no full pipe can hold up another.
        let (say, said) = channel();
        let pipes: [Box<dyn std::io::Read + Send>; 2] = [Box::new(child.stdout.take().unwrap()), Box::new(child.stderr.take().unwrap())];
        for (which, pipe) in pipes.into_iter().enumerate() {
            let say = say.clone();
            std::thread::spawn(move || {
                let mut all = Vec::new();
                let whole = pipe.take(MOST_SAID).read_to_end(&mut all).is_ok() && (all.len() as u64) < MOST_SAID;
                let _ = say.send((which, all, whole));
            });
        }
        let mut both = [Vec::new(), Vec::new()];
        for _ in 0..2 {
            match said.recv_timeout(until.saturating_duration_since(Instant::now())) {
                Ok((which, all, true)) => both[which] = all,
                other => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(format!("{name} {}", if other.is_ok() { "said too much" } else { "did not answer" }));
                }
            }
        }
        let [out, err] = both;
        let ended = child.wait().map_err(|e| format!("{name}: {e}"))?;
        if !ended.success() {
            let why = String::from_utf8_lossy(if err.is_empty() { &out } else { &err }).trim().to_owned();
            return Err(format!("{name} said: {}", if why.is_empty() { ended.to_string() } else { why }));
        }
        Ok(Some(out))
    }
}

/// `a{b}c` as ("", "a"), ("b", "c"). Braces around anything but the name of a fact are only braces.
fn pieces(form: &str) -> Vec<(&str, String)> {
    let mut all = vec![("", String::new())];
    for (n, part) in form.split('{').enumerate() {
        match part.split_once('}').filter(|(name, _)| n > 0 && name.bytes().all(|letter| letter.is_ascii_lowercase() || letter == b'_')) {
            Some((name, then)) => all.push((name, then.into())),
            None => {
                let last = &mut all.last_mut().expect("it begins with one").1;
                *last += if n > 0 { "{" } else { "" };
                *last += part;
            }
        }
    }
    all
}

/// Whether a line has this form, and what stands at each `{name}`: as little as fits but one letter at least, and at the
/// end all the rest.
pub(super) fn fits(form: &str, line: &str) -> Option<Facts> {
    let pieces = pieces(form);
    let mut rest = line.strip_prefix(pieces[0].1.as_str())?;
    let mut found = Facts::new();
    for (n, (name, then)) in pieces.iter().enumerate().skip(1) {
        let last = n + 1 == pieces.len();
        let is = if last { rest.strip_suffix(then.as_str())? } else { &rest[..upto(rest, then)?] };
        found.insert((*name).into(), is.into());
        rest = if last { "" } else { &rest[is.len() + then.len()..] };
    }
    rest.is_empty().then_some(found)
}

fn upto(rest: &str, then: &str) -> Option<usize> {
    let one = rest.chars().next()?.len_utf8();
    rest[one..].find(then).map(|at| one + at)
}
