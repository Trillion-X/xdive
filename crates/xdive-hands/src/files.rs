use crate::kept::Kept;
use crate::person::Fingerprint;
use crate::{disk, lock, Ask, Can, Hand, Out, Touches, Work, PIECE};
use memchr::memmem::Finder;
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs::{self, File, Metadata, OpenOptions};
use std::io::{ErrorKind, Read, Seek, SeekFrom, Write};
#[cfg(unix)]
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::time::SystemTime;

pub(crate) use disk::like;

/// Names in one piece of a folder's list. Even a hundred of the longest names fit a room message.
const NAMES: usize = 100;

/// Reads, writes, changes and lists the owner's files, and puts old ones back.
pub struct Files {
    kept: Kept,
    /// Places no file action may touch.
    closed: Vec<PathBuf>,
    /// One file takes another's place at a time, at each path. A disk that hangs holds up only its own.
    landing: Mutex<BTreeMap<PathBuf, Arc<Mutex<()>>>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReadFile {
    path: String,
    #[serde(default)]
    from: u64,
    bytes: Option<u64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct WriteFile {
    path: String,
    text: Option<String>,
    bytes: Option<u64>,
    sha256: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ChangeFile {
    path: String,
    old: String,
    new: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ListFolder {
    path: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Undo {
    undo: u64,
}

fn failed(path: &Path) -> impl Fn(std::io::Error) -> Out + '_ {
    move |e| Out::Failed(format!("{}: {e}", path.display()))
}

/// Tells whether a file is still the one that was looked at.
#[derive(PartialEq)]
struct Looks {
    bytes: u64,
    changed: Option<SystemTime>,
    #[cfg(unix)]
    number: u64,
    /// Whose it is and who may use it.
    #[cfg(unix)]
    rights: [u32; 3],
}

impl Looks {
    fn of(about: &Metadata) -> Self {
        Self {
            bytes: about.len(),
            changed: about.modified().ok(),
            #[cfg(unix)]
            number: about.ino(),
            #[cfg(unix)]
            rights: [about.mode(), about.uid(), about.gid()],
        }
    }

    /// None: there is nothing at this path.
    fn at(path: &Path) -> Result<Option<Self>, Out> {
        match fs::symlink_metadata(path) {
            Ok(about) if about.is_file() => Ok(Some(Self::of(&about))),
            Ok(about) => Err(not_a_file(path, &about)),
            Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
            Err(e) => Err(failed(path)(e)),
        }
    }
}

fn not_a_file(path: &Path, about: &Metadata) -> Out {
    let what = if about.is_dir() { "a folder" } else { "not an ordinary file" };
    Out::Failed(format!("{} is {what}.", path.display()))
}

/// A new file next to where it will go.
struct New {
    path: Beside,
    file: File,
}

/// Unless it takes the other's place, it goes away by itself.
struct Beside(PathBuf);

/// A name nobody uses, next to this one. After a crash one of ours can still be there, so it is not a sure thing.
fn next_to(target: &Path) -> PathBuf {
    static COUNT: AtomicU64 = AtomicU64::new(1);
    target.with_file_name(format!(".xdive-new-{}-{}", std::process::id(), COUNT.fetch_add(1, SeqCst)))
}

impl New {
    fn beside(target: &Path, make: impl Fn(&Path) -> std::io::Result<File>) -> Result<Self, Out> {
        loop {
            let path = next_to(target);
            match make(&path) {
                Ok(file) => return Ok(Self { path: Beside(path), file }),
                Err(e) if e.kind() == ErrorKind::AlreadyExists => {}
                Err(e) => return Err(failed(target)(e)),
            }
        }
    }
}

impl Drop for Beside {
    fn drop(&mut self) {
        // By now this name holds what it replaced, or nothing.
        let _ = fs::remove_file(&self.0);
    }
}

/// Taking a file's place would get around "you may not write this", so ask that first.
fn may_write(path: &Path) -> Result<(), Out> {
    OpenOptions::new().write(true).open(path).map(drop).map_err(failed(path))
}

/// Copies up to `most` bytes, and looks between pieces whether to go on.
pub(crate) fn pour(work: &Work, from: &mut File, to: &mut File, most: u64) -> Result<u64, Out> {
    let mut piece = vec![0; PIECE];
    let mut done = 0;
    while done < most {
        work.go_on()?;
        let want = PIECE.min(usize::try_from(most - done).unwrap_or(PIECE));
        let got = from.read(&mut piece[..want]).map_err(|e| Out::Failed(e.to_string()))?;
        if got == 0 {
            break;
        }
        to.write_all(&piece[..got]).map_err(|e| Out::Failed(e.to_string()))?;
        done += got as u64;
    }
    Ok(done)
}

/// Opens an ordinary file. Anything else could hold the reader for ever.
fn open(path: &Path) -> Result<(File, Metadata), Out> {
    let about = fs::metadata(path).map_err(failed(path))?;
    if !about.is_file() {
        return Err(not_a_file(path, &about));
    }
    Ok((File::open(path).map_err(failed(path))?, about))
}

/// A folder above it can lead somewhere else between the look and the opening. So whatever was opened tells itself where it
/// is, before anything of it goes out.
fn still_there(opened: &File, path: &Path) -> Result<(), Out> {
    if disk::real(opened).map_err(failed(path))? != path {
        return Err(moved(path));
    }
    Ok(())
}

fn moved(path: &Path) -> Out {
    Out::Failed(format!("{} leads somewhere else now. Nothing was done.", path.display()))
}

/// Every place where `find` starts, up to two: one is wanted, and two is already too many.
fn places(work: &Work, file: &mut File, find: &[u8]) -> Result<Vec<u64>, Out> {
    let finder = Finder::new(find);
    let (mut held, mut start, mut found) = (Vec::new(), 0u64, Vec::new());
    loop {
        work.go_on()?;
        let got = file.take(PIECE as u64).read_to_end(&mut held).map_err(|e| Out::Failed(e.to_string()))?;
        if got == 0 {
            return Ok(found);
        }
        let mut from = 0;
        while let Some(at) = finder.find(&held[from..]) {
            found.push(start + (from + at) as u64);
            if found.len() == 2 {
                return Ok(found);
            }
            from += at + 1;
        }
        // What could still be the beginning of a match that ends in the next piece.
        let done = held.len() - held.len().min(find.len() - 1);
        held.drain(..done);
        start += done as u64;
    }
}

impl Files {
    /// `kept_in` is a folder of the caller's own for old versions, holding at most `kept_bytes`; the oldest go first.
    /// `closed` are the places no file action may touch, such as xDive's own folder and app. `kept_in` always is one.
    /// It fails when one of them is not there, because a place without a real path can't be closed.
    pub fn new(kept_in: PathBuf, kept_bytes: u64, closed: Vec<PathBuf>) -> std::io::Result<Self> {
        let kept = Kept::open(kept_in.clone(), kept_bytes)?;
        let closed = closed.into_iter().chain([kept_in]);
        let real = |place: PathBuf| fs::canonicalize(&place).map_err(|e| std::io::Error::new(e.kind(), format!("{}: {e}", place.display())));
        Ok(Self { kept, closed: closed.map(real).collect::<Result<_, _>>()?, landing: Mutex::default() })
    }

    /// Where a path really leads, through every link. The last part may not exist yet.
    fn place(&self, path: &str) -> Result<PathBuf, Out> {
        let path = Path::new(path);
        if !path.is_absolute() {
            return Err(Out::Refused(format!("{} is not a full path.", path.display())));
        }
        let real = match fs::symlink_metadata(path) {
            Ok(_) => fs::canonicalize(path).map_err(failed(path))?,
            Err(e) if e.kind() == ErrorKind::NotFound => {
                let (Some(folder), Some(name)) = (path.parent(), path.file_name()) else { return Err(failed(path)(e)) };
                fs::canonicalize(folder).map_err(failed(folder))?.join(name)
            }
            Err(e) => return Err(failed(path)(e)),
        };
        if self.closed.iter().any(|closed| inside(&real, closed)) {
            return Err(Out::Refused(format!("{} belongs to xDive itself, and guests' file actions stay out of it.", path.display())));
        }
        if of_a_program(&real) {
            return Err(Out::Refused(format!("{} is the inside of a running program.", path.display())));
        }
        Ok(real)
    }

    /// The path the rules were told, if it still leads to the same place.
    fn told(&self, touches: &Value) -> Result<PathBuf, Out> {
        let path = touches["path"].as_str().unwrap_or_default();
        let now = self.place(path)?;
        if now != Path::new(path) {
            return Err(moved(path.as_ref()));
        }
        Ok(now)
    }

    fn read(&self, ask: &Ask, path: PathBuf, work: &Work) -> Result<Value, Out> {
        let ReadFile { from, bytes, .. } = ask.read()?;
        let (mut file, about) = open(&path)?;
        still_there(&file, &path)?;
        file.seek(SeekFrom::Start(from)).map_err(failed(&path))?;
        work.say(Out::Words(json!({"path": path, "bytes": about.len()})))?;
        let (mut left, mut hash, mut sent) = (bytes.unwrap_or(u64::MAX), Fingerprint::new(), 0u64);
        while left > 0 {
            let mut piece = Vec::new();
            (&file).take(left.min(PIECE as u64)).read_to_end(&mut piece).map_err(failed(&path))?;
            if piece.is_empty() {
                break;
            }
            hash.add(&piece);
            sent += piece.len() as u64;
            left -= piece.len() as u64;
            work.say(Out::Bytes("file", piece))?;
        }
        Ok(json!({"bytes": sent, "sha256": hash.hex()}))
    }

    fn write(&self, ask: &Ask, path: PathBuf, work: &Work) -> Result<Value, Out> {
        let WriteFile { text, bytes, sha256, .. } = ask.read()?;
        if Looks::at(&path)?.is_some() {
            may_write(&path)?;
        }
        let mut new = New::beside(&path, disk::hidden)?;
        let (mut hash, mut came) = (Fingerprint::new(), 0u64);
        let mut put = |piece: &[u8]| {
            hash.add(piece);
            came += piece.len() as u64;
            new.file.write_all(piece).map_err(failed(&path)).map(|()| came)
        };
        let promised = match (text, bytes, sha256) {
            (Some(text), None, None) => {
                work.takes_nothing();
                put(text.as_bytes())?;
                None
            }
            (None, Some(bytes), Some(sha256)) => {
                let mut came = 0;
                while came < bytes {
                    came = put(&work.next()?.ok_or(Out::Stopped)?)?;
                }
                work.takes_nothing();
                Some((bytes, sha256))
            }
            _ => return Err(Out::Refused("Give its text, or its size in bytes and its sha256, and then the bytes.".into())),
        };
        let sha256 = hash.hex();
        if promised.is_some_and(|promised| promised != (came, sha256.clone())) {
            return Err(Out::Failed("What arrived is not what was promised. Nothing was changed.".into()));
        }
        self.land(work, &path, Landing::of(new), json!({"path": path, "bytes": came, "sha256": sha256}))
    }

    fn change(&self, ask: &Ask, path: PathBuf, work: &Work) -> Result<Value, Out> {
        let ChangeFile { old, new: by, .. } = ask.read()?;
        if old.is_empty() {
            return Err(Out::Refused("Say which text to change.".into()));
        }
        let (mut from, about) = open(&path)?;
        still_there(&from, &path)?;
        let at = match places(work, &mut from, old.as_bytes())?[..] {
            [at] => at,
            [] => return Err(Out::Failed("That text is not in the file. Nothing was changed.".into())),
            _ => return Err(Out::Failed("That text is in the file more than once. Give more of what is around it.".into())),
        };
        let mut new = New::beside(&path, disk::hidden)?;
        from.rewind().map_err(failed(&path))?;
        pour(work, &mut from, &mut new.file, at)?;
        new.file.write_all(by.as_bytes()).map_err(failed(&path))?;
        from.seek(SeekFrom::Start(at + old.len() as u64)).map_err(failed(&path))?;
        pour(work, &mut from, &mut new.file, u64::MAX)?;
        let landing = Landing { made_from: Some(Looks::of(&about)), ..Landing::of(new) };
        self.land(work, &path, landing, json!({"path": path, "at": at}))
    }

    fn undo(&self, ask: &Ask, path: PathBuf, work: &Work) -> Result<Value, Out> {
        let Undo { undo } = ask.read()?;
        let (_, old) = self.kept(ask, undo)?;
        let mut new = None;
        if let Some(old) = &old {
            let (mut from, _) = open(old)?;
            let mut to = New::beside(&path, disk::hidden)?;
            pour(work, &mut from, &mut to.file, u64::MAX)?;
            new = Some(to);
        }
        let there = new.is_some();
        self.land(work, &path, Landing { new, made_from: None, like: old, must_keep: true }, json!({"path": path, "there": there}))
    }

    /// Only whoever replaced it, or the owner's own side, can have it back.
    fn kept(&self, ask: &Ask, number: u64) -> Result<(String, Option<PathBuf>), Out> {
        let kept = self.kept.find(number).filter(|(was, _)| ask.from.as_ref().is_none_or(|from| was.guest.as_ref() == Some(&from.key)));
        kept.map(|(was, old)| (was.path, old)).ok_or_else(|| Out::Refused(format!("Nothing of yours is kept with number {number}.")))
    }

    /// One lock for each path, so that a disk that hangs holds up nobody else.
    fn landing(&self, path: &Path) -> Arc<Mutex<()>> {
        lock(&self.landing).entry(path.into()).or_default().clone()
    }

    /// The one moment in which something changes, for whatever is there then. That is kept first. No new file means
    /// there was none before, so the path is emptied.
    fn land(&self, work: &Work, path: &Path, landing: Landing, mut words: Value) -> Result<Value, Out> {
        let Landing { new, made_from, like, must_keep } = landing;
        let changed = || Out::Failed(format!("{} was changed by someone else meanwhile. Nothing was changed.", path.display()));
        let now = Looks::at(path)?;
        if made_from.is_some() && made_from != now {
            return Err(changed());
        }
        if now.is_some() {
            may_write(path)?;
        }
        let ready = |New { path: new, file }: New| {
            match like.as_deref().or(now.is_some().then_some(path)) {
                Some(old) => disk::like(old, &new.0, &file, false),
                // Only another new file knows what the system gives here.
                None => disk::show(&file, &New::beside(path, |path| File::create_new(path))?.file),
            }
            // So that a power cut leaves the old file or the new one, never half of one. The file is closed after this,
            // because Windows doesn't let an open one take a place.
            .and_then(|()| file.sync_all())
            .map_err(failed(path))
            .map(|()| new)
        };
        let new = new.map(ready).transpose()?;
        let kept = self.kept.keep(work, path, now.is_some())?;
        if must_keep && kept.is_none() {
            return Err(Out::Refused(format!("{} is too big to keep now, and this would lose it. Nothing was changed.", path.display())));
        }
        words["undo"] = json!(kept.as_ref().map(|kept| kept.number));
        let landing = self.landing(path);
        let landed = work.step(|| {
            let _one = lock(&landing);
            if self.place(&path.to_string_lossy())? != path || Looks::at(path)? != now {
                return Err(changed());
            }
            match (new, &now) {
                (Some(new), Some(_)) => {
                    let mine = Looks::at(&new.0)?;
                    // Somebody can still have been faster. Then what came out is not what was kept.
                    if disk::swap(&new.0, path).map_err(failed(path))? && Looks::at(&new.0)? != now {
                        let back = disk::swap(&new.0, path);
                        if back.is_ok() && Looks::at(&new.0)? == mine {
                            return Err(changed());
                        }
                        let at = new.0.display().to_string();
                        std::mem::forget(new);
                        return Err(Out::Failed(format!("{} was changed by someone else just then. That version is {at}.", path.display())));
                    }
                }
                (Some(new), None) => put(&new.0, path, changed)?,
                (None, Some(_)) => {
                    let aside = next_to(path);
                    put(path, &aside, changed)?;
                    if Looks::at(&aside)? != now {
                        put(&aside, path, changed)?;
                        return Err(changed());
                    }
                    fs::remove_file(&aside).map_err(failed(path))?;
                }
                (None, None) => {}
            }
            if let Some(kept) = kept {
                kept.landed();
            }
            Ok(work.done(words))
        });
        drop(landing);
        lock(&self.landing).retain(|_, landing| Arc::strong_count(landing) > 1);
        self.kept.trim();
        landed
    }

    fn list(&self, path: PathBuf, work: &Work) -> Result<Value, Out> {
        let (mut names, mut count) = (Vec::new(), 0u64);
        let folder = disk::folder(&path).map_err(failed(&path))?;
        still_there(&folder, &path)?;
        for entry in fs::read_dir(disk::way(&folder, &path).map_err(failed(&path))?).map_err(failed(&path))? {
            work.go_on()?;
            let entry = entry.map_err(failed(&path))?;
            // A file can go while the folder is read.
            let Ok(about) = entry.metadata() else { continue };
            let kind = match about.file_type() {
                kind if kind.is_dir() => "folder",
                kind if kind.is_file() => "file",
                kind if kind.is_symlink() => "link",
                _ => "other",
            };
            let changed = about.modified().ok().and_then(|at| at.duration_since(SystemTime::UNIX_EPOCH).ok());
            names.push(json!({"name": entry.file_name().to_string_lossy(), "is": kind, "bytes": about.len(),
                "changed_ms": changed.map(|at| at.as_millis() as u64)}));
            count += 1;
            if names.len() == NAMES {
                work.say(Out::Words(json!({"entries": std::mem::take(&mut names)})))?;
            }
        }
        if !names.is_empty() {
            work.say(Out::Words(json!({"entries": names})))?;
        }
        Ok(json!({"path": path, "count": count}))
    }
}

/// What is to land, and what it depends on.
struct Landing {
    /// None: the path is to be empty.
    new: Option<New>,
    /// It was made out of this one, so it can only replace that.
    made_from: Option<Looks>,
    /// Whose owner, permissions and notes it gets. None: those of what it replaces.
    like: Option<PathBuf>,
    /// Refuse instead of losing what is there now.
    must_keep: bool,
}

impl Landing {
    fn of(new: New) -> Self {
        Self { new: Some(new), made_from: None, like: None, must_keep: false }
    }
}

fn put(from: &Path, to: &Path, there: impl Fn() -> Out) -> Result<(), Out> {
    disk::put(from, to).map_err(|e| if e.kind() == ErrorKind::AlreadyExists { there() } else { failed(to)(e) })
}

/// On Linux a program's memory, and this service's own, can be read like a file.
fn of_a_program(path: &Path) -> bool {
    let number = path.strip_prefix("/proc").ok().and_then(|rest| rest.iter().next()?.to_str());
    cfg!(target_os = "linux") && number.is_some_and(|number| number.bytes().all(|byte| byte.is_ascii_digit()))
}

/// By name, and where the system has numbers for folders by those too: a Mac reaches one folder by several names.
fn inside(path: &Path, closed: &Path) -> bool {
    if path.starts_with(closed) {
        return true;
    }
    #[cfg(windows)]
    {
        let fold = |p: &Path| p.to_string_lossy().to_lowercase();
        let (p, c) = (fold(path), fold(closed));
        if Path::new(&p).starts_with(Path::new(&c)) {
            return true;
        }
    }
    #[cfg(unix)]
    {
        let number = |path: &Path| fs::metadata(path).ok().map(|about| (about.dev(), about.ino()));
        let closed = number(closed);
        closed.is_some() && path.ancestors().any(|above| number(above) == closed)
    }
    #[cfg(not(unix))]
    false
}

impl Hand for Files {
    fn can(&self) -> Vec<Can> {
        let mut can: Vec<Can> = serde_json::from_str(include_str!("../read-data/files.json")).expect("checked by the tests");
        for action in can.iter_mut().filter(|action| action.name == "undo") {
            action.here = json!({"keeps_at_most_bytes": self.kept.limit});
        }
        can
    }

    fn touches(&self, ask: &Ask, _: &Work) -> Result<Touches, Out> {
        let path = match ask.action.as_str() {
            "read" => ask.read::<ReadFile>()?.path,
            "write" => ask.read::<WriteFile>()?.path,
            "change" => ask.read::<ChangeFile>()?.path,
            "list" => ask.read::<ListFolder>()?.path,
            _ => self.kept(ask, ask.read::<Undo>()?.undo)?.0,
        };
        let path = self.place(&path)?;
        let name = path.to_str().ok_or_else(|| Out::Failed("Its real name is not text.".into()))?;
        Ok(json!({"path": name}).into())
    }

    fn act(&self, ask: &Ask, touches: &Value, work: &Arc<Work>) -> Result<Value, Out> {
        let path = self.told(touches)?;
        match ask.action.as_str() {
            "read" => self.read(ask, path, work),
            "write" => self.write(ask, path, work),
            "change" => self.change(ask, path, work),
            "list" => self.list(path, work),
            _ => self.undo(ask, path, work),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The door looks before a file takes its place, but one can still appear right after that.
    #[test]
    fn a_new_file_takes_no_others_place() {
        let at = |name: &str| std::env::temp_dir().join(format!("xdive-hands-{name}-{}", std::process::id()));
        let (new, there) = (at("new"), at("there"));
        fs::write(&new, "new").unwrap();
        fs::write(&there, "there").unwrap();
        assert_eq!(disk::put(&new, &there).unwrap_err().kind(), ErrorKind::AlreadyExists);
        assert_eq!(fs::read_to_string(&there).unwrap(), "there");
        fs::remove_file(&there).unwrap();
        disk::put(&new, &there).unwrap();
        assert_eq!(fs::read_to_string(&there).unwrap(), "new");
        fs::remove_file(&there).unwrap();
    }

    /// As if the disk of one of them hung right when a file lands.
    #[test]
    fn a_disk_that_hangs_holds_up_no_other_path() {
        let place = std::env::temp_dir().join(format!("xdive-hands-hangs-{}", std::process::id()));
        fs::create_dir(&place).unwrap();
        let place = place.canonicalize().unwrap();
        let files = Arc::new(Files::new(place.join("kept"), 1 << 20, vec![]).unwrap());
        let checks = crate::Checks { proof: Box::new(|_, _, _, _| true), rules: Box::new(|_, _| crate::Rule::Go) };
        let (_door, owner) = crate::Door::open(checks, vec![files.clone()]).unwrap();
        let landing = files.landing(&place.join("hangs"));
        let hangs = lock(&landing);
        let write = |name: &str| owner.ask("write", json!({"path": place.join(name), "text": "x"}));
        let slow = write("hangs");
        assert!(matches!(write("healthy").last(), Some(Out::Done(_))));
        std::thread::sleep(std::time::Duration::from_millis(50));
        assert!(!place.join("hangs").exists());
        drop(hangs);
        assert!(matches!(slow.last(), Some(Out::Done(_))));
        fs::remove_dir_all(place).unwrap();
    }
}
