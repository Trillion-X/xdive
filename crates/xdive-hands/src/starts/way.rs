//! The only place that touches a path of the owner's, for looking, removing and undoing alike. `Ways::walk` goes there one
//! step at a time and keeps the folder open, so that nobody can put another one in its place afterwards. What it gives back is
//! a `Spot`, a name in that open folder, and only a `Spot` can be read, moved, made or deleted.

use super::disk;
use crate::person::Fingerprint;
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::{Deserialize, Serialize};
use std::ffi::OsString;
use std::fs::{self, File, Metadata, OpenOptions};
use std::io::{self, ErrorKind, Read as _, Write as _};
use std::path::{Path, PathBuf, MAIN_SEPARATOR_STR};
use std::sync::Arc;
use std::time::Duration;

/// The most of one file that is read, kept and copied. What starts things is small.
const BIG: u64 = 1 << 20;
/// The most things of one folder.
const MANY: usize = 20_000;
/// How deep folders in folders are followed. The rows say so.
pub(super) const DEEP: usize = 4;

const NOTHING: &str = "it leads to nothing";
const ELSEWHERE: &str = "it is on another disk, not read";
/// What takes a place, or has left it, has a name that begins like this until all is done.
pub(super) const HIDDEN: &str = ".xdive-";

/// What one path holds.
#[derive(Clone, Default, Serialize, Deserialize)]
pub(super) struct Held {
    /// Where it leads, if it is a link. All the rest is then about the thing it leads to.
    pub link: Option<String>,
    #[serde(with = "as_text")]
    pub bytes: Option<Vec<u8>>,
    /// Who may read, write and run it: the permissions, and the access list.
    pub mode: u32,
    #[serde(with = "as_text")]
    pub rights: Option<Vec<u8>>,
    /// The same mark means the same thing is there.
    pub mark: String,
    /// Why it can't be read.
    pub why: Option<String>,
}

impl Held {
    fn cant(why: String) -> Self {
        Self { mark: mark([why.as_bytes()]), why: Some(why), ..Self::default() }
    }

    /// The mark of what stands at the path itself: for a link only where it says it leads.
    pub fn own(&self) -> String {
        self.link.as_ref().map_or_else(|| self.mark.clone(), |link| mark([b"link", link.as_bytes()]))
    }
}

mod as_text {
    use super::*;
    use serde::{Deserializer, Serializer};

    pub fn serialize<S: Serializer>(bytes: &Option<Vec<u8>>, to: S) -> Result<S::Ok, S::Error> {
        bytes.as_ref().map(|bytes| STANDARD.encode(bytes)).serialize(to)
    }

    pub fn deserialize<'a, D: Deserializer<'a>>(from: D) -> Result<Option<Vec<u8>>, D::Error> {
        Option::<String>::deserialize(from)?.map(|text| STANDARD.decode(text).map_err(serde::de::Error::custom)).transpose()
    }
}

/// Every part with its length first, so that none can grow into its neighbour.
pub(super) fn mark<'a>(parts: impl IntoIterator<Item = &'a [u8]>) -> String {
    let mut all = Fingerprint::new();
    for part in parts {
        all.add(&(part.len() as u64).to_be_bytes());
        all.add(part);
    }
    all.hex()
}

/// A path as text that leads back to it, also when its name is not text.
pub(super) fn path_text(path: &Path) -> String {
    match path.to_str() {
        Some(text) => text.into(),
        #[cfg(unix)]
        None => {
            let bytes = std::os::unix::ffi::OsStrExt::as_bytes(path.as_os_str());
            format!("\0{}", STANDARD.encode(bytes))
        }
        #[cfg(not(unix))]
        None => path.to_string_lossy().into(),
    }
}

pub(super) fn text_path(text: &str) -> PathBuf {
    #[cfg(unix)]
    if let Some(bytes) = text.strip_prefix('\0').and_then(|text| STANDARD.decode(text).ok()) {
        return <OsString as std::os::unix::ffi::OsStringExt>::from_vec(bytes).into();
    }
    text.into()
}

/// What tells two things apart that can't be read: enough to see that one was put in the other's place. `since`: with the time
/// that no program can put back. Moving a thing changes that too, so it is not for what we move ourselves.
fn looks(about: &Metadata, since: bool) -> String {
    #[cfg(unix)]
    let (number, since) = {
        use std::os::unix::fs::MetadataExt;
        (about.ino(), since.then(|| (about.ctime(), about.ctime_nsec())))
    };
    #[cfg(not(unix))]
    let (number, since) = (0, since.then_some(()));
    // A folder has a size and a time too, but those change with what is in it, and `inside` tells that better.
    let (bytes, changed) = if about.is_dir() { (0, None) } else { (about.len(), Some((about.modified().ok(), since))) };
    format!("{number} {:?} {bytes} {changed:?} {:?}", about.file_type(), about.created().ok())
}

/// Why nobody goes there.
pub(super) enum Stop {
    /// There is no such place. If there were, it would be this one.
    Nothing(PathBuf),
    Why(String),
}

impl Stop {
    pub fn say(self) -> String {
        match self {
            Self::Nothing(_) => NOTHING.into(),
            Self::Why(why) => why,
        }
    }
}

impl From<io::Error> for Stop {
    fn from(e: io::Error) -> Self {
        if matches!(e.kind(), ErrorKind::NotFound | ErrorKind::NotADirectory) { Self::Nothing(PathBuf::new()) } else { Self::Why(e.to_string()) }
    }
}

/// A folder that is open.
pub(super) struct Folder {
    _open: File,
    /// Leads to this open folder, whatever happens to its name.
    way: PathBuf,
    /// Where it was found.
    at: PathBuf,
    /// Which disk it is on.
    disk: Option<u64>,
}

impl Folder {
    pub fn name(self: &Arc<Self>, name: impl Into<OsString>) -> Spot {
        Spot { folder: self.clone(), name: name.into() }
    }

    pub fn list(&self) -> io::Result<impl Iterator<Item = io::Result<(OsString, fs::FileType)>>> {
        Ok(fs::read_dir(&self.way)?.map(|one| one.and_then(|one| Ok((one.file_name(), one.file_type()?)))))
    }
}

/// One name in an open folder. Whether something is there is another question. No name: the folder itself.
pub(super) struct Spot {
    folder: Arc<Folder>,
    name: OsString,
}

impl Spot {
    pub fn beside(&self, name: String) -> Self {
        self.folder.name(name)
    }

    pub fn at(&self) -> PathBuf {
        if self.name.is_empty() { self.folder.at.clone() } else { self.folder.at.join(&self.name) }
    }

    fn path(&self) -> PathBuf {
        self.folder.way.join(&self.name)
    }

    /// Moves it on its own disk, and never onto something.
    pub fn put(&self, to: &Self) -> io::Result<()> {
        let (from, to) = (self.path(), to.path());
        let done = disk::put(&from, &to);
        // A folder goes into another one only when it may be written to. A guest can have taken that away.
        #[cfg(unix)]
        if done.as_ref().is_err_and(|e| e.kind() == ErrorKind::PermissionDenied) {
            use std::os::unix::fs::PermissionsExt;
            let about = fs::symlink_metadata(&from)?;
            if about.is_dir() && about.permissions().mode() & 0o200 == 0 {
                allow(&from, 0o700)?;
                let done = disk::put(&from, &to);
                return allow(if done.is_ok() { &to } else { &from }, about.permissions().mode() & 0o7777).and(done);
            }
        }
        done
    }

    /// Only an ordinary file, and not more than this.
    pub fn read(&self, most: u64) -> Result<Vec<u8>, String> {
        let (mut words, (file, _)) = (Vec::new(), open_file(&self.path(), most)?);
        file.take(most).read_to_end(&mut words).map_err(|e| e.to_string())?;
        Ok(words)
    }

    /// Whole or not at all, for this user only, and in the place of what is there.
    pub fn write(&self, words: &[u8]) -> io::Result<()> {
        let new = self.beside(random()?);
        let done = new_file(&new.path()).and_then(|mut file| file.write_all(words).and_then(|()| file.sync_all())).and_then(|()| fs::rename(new.path(), self.path()));
        if done.is_err() {
            let _ = fs::remove_file(new.path());
        }
        done
    }

    /// Makes here what was held, a file or a link, whole or not at all.
    pub fn make(&self, held: &Held) -> io::Result<()> {
        let path = self.path();
        if let Some(link) = &held.link {
            return symlink(&text_path(link), &path);
        }
        let words = held.bytes.as_ref().ok_or_else(|| io::Error::other("what was there before could not be read then, so it can't be put back"))?;
        let mut file = new_file(&path)?;
        let done = file.write_all(words).and_then(|()| {
            // Also when it had no access list: a folder can give one to all that is made in it.
            #[cfg(unix)]
            {
                rights::give(&file, held.rights.as_deref().unwrap_or_default())?;
                file.set_permissions(std::os::unix::fs::PermissionsExt::from_mode(held.mode))?;
            }
            file.sync_all()
        });
        if done.is_err() {
            let _ = fs::remove_file(&path);
        }
        done
    }
}

/// A name nobody can guess. The dot in front keeps it from being started, should it stay after a crash.
pub(super) fn random() -> io::Result<String> {
    let mut random = [0; 8];
    ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut random).map_err(|_| io::Error::other("there is no randomness"))?;
    Ok(format!("{HIDDEN}{:016x}", u64::from_be_bytes(random)))
}

/// Who may use it, and never through a link.
#[cfg(unix)]
fn allow(path: &Path, mode: u32) -> io::Result<()> {
    let path = std::ffi::CString::new(std::os::unix::ffi::OsStrExt::as_bytes(path.as_os_str()))?;
    // Safe: the name ends in a zero and outlives the call.
    let done = unsafe { libc::fchmodat(libc::AT_FDCWD, path.as_ptr(), mode as libc::mode_t, libc::AT_SYMLINK_NOFOLLOW) };
    if done == 0 { Ok(()) } else { Err(io::Error::last_os_error()) }
}

/// A new file that only this user can read, from the first byte on.
fn new_file(path: &Path) -> io::Result<File> {
    let mut open = OpenOptions::new();
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut open, 0o600);
    open.write(true).create_new(true).open(path)
}

#[cfg(unix)]
fn symlink(to: &Path, at: &Path) -> io::Result<()> {
    std::os::unix::fs::symlink(to, at)
}

/// Windows has two kinds. Without its developer mode only an administrator may make one, and then this fails.
#[cfg(windows)]
fn symlink(to: &Path, at: &Path) -> io::Result<()> {
    if at.with_file_name(to).is_dir() {
        return std::os::windows::fs::symlink_dir(to, at);
    }
    std::os::windows::fs::symlink_file(to, at)
}

/// Opens a folder and never a link to one. Only to go through it, which is all that some folders allow.
#[cfg(unix)]
fn step(path: &Path) -> io::Result<File> {
    #[cfg(target_os = "macos")]
    let how = libc::O_SEARCH;
    #[cfg(not(target_os = "macos"))]
    let how = libc::O_PATH | libc::O_DIRECTORY;
    let mut open = OpenOptions::new();
    std::os::unix::fs::OpenOptionsExt::custom_flags(&mut open, how | libc::O_NOFOLLOW);
    open.read(true).open(path)
}

#[cfg(windows)]
use disk::folder as step;

/// The same number means the same folder.
#[cfg(unix)]
fn number(about: &Metadata) -> Option<(u64, u64)> {
    Some((std::os::unix::fs::MetadataExt::dev(about), std::os::unix::fs::MetadataExt::ino(about)))
}

#[cfg(windows)]
fn number(_: &Metadata) -> Option<(u64, u64)> {
    None
}

/// Which disk something open is on. Linux can hang one part of a disk into another, and btrfs counts devices within one disk, so
/// there it is the number of the mount.
fn disk_of(open: &File) -> Option<u64> {
    #[cfg(target_os = "linux")]
    return fs::read_to_string(format!("/proc/self/fdinfo/{}", std::os::fd::AsRawFd::as_raw_fd(open))).ok()?.lines().find_map(|line| line.strip_prefix("mnt_id:"))?.trim().parse().ok();
    #[cfg(not(target_os = "linux"))]
    number(&open.metadata().ok()?).map(|(disk, _)| disk)
}

/// As a Mac compares names: "documents" and "Documentſ" lead to Documents.
fn fold(path: &Path) -> PathBuf {
    path.to_string_lossy().to_uppercase().to_lowercase().into()
}

/// Which places are closed: the system asks the owner already when a program looks at something in there.
#[derive(Clone)]
pub(super) struct Ways {
    /// With what they are called. Without words it is open, inside one that is closed.
    closed: Vec<(PathBuf, String)>,
    /// Whether this system asks at all.
    asks: bool,
    /// A Mac has other ways to spell the way home, such as /System/Volumes/Data/Users/sam. Its number is always the same.
    home: Option<((u64, u64), PathBuf)>,
    /// Those of the system and of the home.
    disks: [Option<u64>; 2],
}

impl Ways {
    pub fn new(closed: impl Iterator<Item = (PathBuf, String)>, home: Option<PathBuf>) -> Self {
        let closed: Vec<_> = closed.map(|(place, words)| (fold(&place), words)).collect();
        let disks = [Some(Path::new(MAIN_SEPARATOR_STR)), home.as_deref()].map(|place| disk_of(&disk::folder(place?).ok()?));
        let home = home.and_then(|home| Some((number(&fs::metadata(&home).ok()?)?, home)));
        Self { asks: !closed.is_empty(), closed, home, disks }
    }

    /// The same, and this place of the caller's own is open, wherever it lies.
    pub fn with(&self, ours: &Path) -> Self {
        let mut all = self.clone();
        all.closed.push((fold(ours), String::new()));
        all
    }

    /// The folder of the caller's own: made when it is missing, and for this user only.
    pub fn ours(&self, path: &Path) -> Result<Arc<Folder>, String> {
        let spot = self.walk(path, false, true).map_err(Stop::say)?;
        let _ = fs::create_dir(spot.path());
        if fs::symlink_metadata(spot.path()).is_ok_and(|about| !about.is_dir()) {
            return Err("it is a link, or no folder, so nothing is kept there".into());
        }
        let folder = self.enter(&spot).map_err(Stop::say)?;
        #[cfg(unix)]
        fs::set_permissions(&folder.way, std::os::unix::fs::PermissionsExt::from_mode(0o700)).map_err(|e| e.to_string())?;
        Ok(folder)
    }

    /// Tells by its name alone whether this is a closed place or lies in one.
    fn open(&self, spot: &Spot) -> Result<(), Stop> {
        let at = fold(&spot.at());
        let Some((_, words)) = self.closed.iter().filter(|(place, _)| at.starts_with(place)).max_by_key(|(place, _)| place.as_os_str().len()) else { return Ok(()) };
        let on_the_way = self.closed.iter().any(|(place, words)| words.is_empty() && place.starts_with(&at));
        if words.is_empty() || on_the_way { Ok(()) } else { Err(Stop::Why(format!("it leads to {words}, not read"))) }
    }

    fn enter(&self, spot: &Spot) -> Result<Arc<Folder>, Stop> {
        self.open(spot)?;
        let open = step(&spot.path())?;
        let (about, disk) = (number(&open.metadata()?), disk_of(&open));
        let home = self.home.as_ref().filter(|(home, _)| Some(*home) == about).map(|(_, home)| home.clone());
        let below = self.home.as_ref().is_some_and(|(_, home)| spot.at().starts_with(home));
        // Anybody can hang a disk into a folder of theirs. It can be the owner's, one that a Mac asks about, or one that never
        // answers. The home itself may be on any.
        if disk != spot.folder.disk && home.is_none() && (below || self.asks && !self.disks.contains(&disk)) {
            return Err(Stop::Why(ELSEWHERE.into()));
        }
        let at = home.unwrap_or_else(|| spot.at());
        Ok(Arc::new(Folder { way: disk::way(&open, &at)?, _open: open, at, disk }))
    }

    /// Goes to a path one step at a time, and stops before a closed place. `through`: also through a link at its very end.
    /// `make`: folders that are missing on the way.
    pub fn walk(&self, path: &Path, through: bool, make: bool) -> Result<Spot, Stop> {
        let parts = |path: &Path| path.components().rev().map(|part| part.as_os_str().to_owned()).collect::<Vec<_>>();
        let root = |at: PathBuf| step(&at).map(|open| vec![Arc::new(Folder { disk: disk_of(&open), _open: open, way: at.clone(), at })]);
        let (mut todo, mut way, mut links) = (parts(path), root(MAIN_SEPARATOR_STR.into())?, 0);
        let here = |way: &[Arc<Folder>], name| way.last().expect("the root stays").name(name);
        while let Some(part) = todo.pop() {
            match part.to_str() {
                Some(MAIN_SEPARATOR_STR) => way.truncate(1),
                Some(".") => {}
                Some("..") => way.truncate((way.len() - 1).max(1)),
                Some(disk) if cfg!(windows) && disk.ends_with(':') => way = root(format!("{disk}\\").into())?,
                _ => {
                    let spot = here(&way, part);
                    // Before anything is asked about it.
                    self.open(&spot)?;
                    if todo.is_empty() && !through {
                        return Ok(spot);
                    }
                    if let Ok(link) = fs::read_link(spot.path()) {
                        links += 1;
                        if links > 40 {
                            return Err(Stop::Why("it leads in a circle".into()));
                        }
                        todo.extend(parts(&link));
                        continue;
                    }
                    if todo.is_empty() {
                        return Ok(spot);
                    }
                    if make {
                        let _ = fs::create_dir(spot.path());
                    }
                    way.push(self.enter(&spot).map_err(|why| match why {
                        Stop::Nothing(_) => Stop::Nothing(todo.iter().rev().fold(spot.at(), |at, part| at.join(part))),
                        why => why,
                    })?);
                }
            }
        }
        Ok(here(&way, OsString::new()))
    }

    /// What stands at the spot itself. A link is not followed. None: nothing.
    pub fn itself(&self, spot: &Spot) -> Option<Held> {
        let about = match fs::symlink_metadata(spot.path()) {
            Ok(about) => about,
            Err(e) if e.kind() == ErrorKind::NotFound => return None,
            Err(e) => return Some(Held::cant(e.to_string())),
        };
        if about.is_symlink() {
            return Some(Held { link: Some(path_text(&fs::read_link(spot.path()).unwrap_or_default())), ..Held::default() });
        }
        let unread = |why: String| {
            let mut all = looks(&about, false);
            if about.is_dir() {
                self.inside(spot, 0, &mut all);
            }
            Some(Held { mark: mark([all.as_bytes()]), why: Some(why), ..Held::default() })
        };
        #[cfg(unix)]
        if self.asks && about.is_file() && std::os::unix::fs::MetadataExt::nlink(&about) > 1 {
            // The other name can be in a closed place, and nothing says where it is.
            return unread("it has a second name somewhere else, so it was not read".into());
        }
        // Something that is just being written is whole a moment later. Something that always changes is a trick.
        for _ in 0..5 {
            match bytes(&spot.path()) {
                Ok(held) => return Some(held),
                Err(why) if why == MOVING => std::thread::sleep(FRESH),
                Err(why) => return unread(why),
            }
        }
        unread(MOVING.into())
    }

    /// The mark of what stands there itself.
    pub fn own(&self, spot: &Spot) -> Option<String> {
        self.itself(spot).map(|held| held.own())
    }

    /// What a path holds, with the place where it stands, and the one it leads to. None: there is nothing. Without a place it
    /// was not looked at, and why it can't be read says where it leads.
    pub fn held(&self, path: &Path) -> Option<(Held, Option<PathBuf>, Option<PathBuf>)> {
        let spot = match self.walk(path, false, false) {
            Ok(spot) => spot,
            Err(Stop::Nothing(_)) => return None,
            Err(why) => return Some((Held::cant(why.say()), None, None)),
        };
        let (held, at) = (self.itself(&spot)?, spot.at());
        if held.link.is_none() {
            return Some((held, Some(at.clone()), Some(at)));
        }
        let (behind, real) = match self.walk(&at, true, false) {
            Err(why) => (Held::cant(why.say()), None),
            // What is in there can be anything, and as much as somebody likes.
            Ok(real) if fs::symlink_metadata(real.path()).is_ok_and(|about| about.is_dir()) => (Held::cant(format!("it leads to a folder, {}, not read", real.at().display())), None),
            Ok(real) => (self.itself(&real).unwrap_or_else(|| Held::cant(NOTHING.into())), Some(real.at())),
        };
        Some((Held { link: held.link, ..behind }, Some(at), real))
    }

    /// Where something really is, or would be.
    pub fn real(&self, path: &Path) -> Option<PathBuf> {
        match self.walk(path, true, false) {
            Ok(spot) => Some(spot.at()),
            Err(Stop::Nothing(at)) => Some(at),
            Err(_) => None,
        }
    }

    /// What is in a folder.
    pub fn names(&self, folder: &Path) -> Result<Vec<(OsString, fs::FileType)>, Stop> {
        let spot = self.walk(folder, true, false)?;
        let mut all = self.enter(&spot)?.list()?.take(MANY + 1).collect::<io::Result<Vec<_>>>()?;
        if all.len() > MANY {
            return Err(Stop::Why(format!("it has more than {MANY} things in it")));
        }
        all.sort_by(|(one, _), (other, _)| one.cmp(other));
        Ok(all)
    }

    /// The names and times in a folder, and in the folders in it.
    fn inside(&self, folder: &Spot, down: usize, all: &mut String) {
        let Ok(folder) = self.enter(folder) else { return };
        let mut names: Vec<_> = folder.list().into_iter().flatten().flatten().take(MANY).map(|(name, _)| name).collect();
        names.sort();
        for name in names {
            let spot = folder.name(name);
            let Some(about) = self.open(&spot).ok().and_then(|()| fs::symlink_metadata(spot.path()).ok()) else { continue };
            *all += &format!("{:?} {}\n", spot.name, looks(&about, true));
            if about.is_dir() && down < DEEP && all.len() < BIG as usize {
                self.inside(&spot, down + 1, all);
            }
        }
    }

    /// Deletes a thing, and a folder with all that is in it. A disk that hangs in there stays, with all that is on it.
    pub fn delete(&self, spot: &Spot) -> io::Result<()> {
        if !fs::symlink_metadata(spot.path())?.is_dir() {
            return fs::remove_file(spot.path());
        }
        let same = |folder: Arc<Folder>| if folder.disk == spot.folder.disk { Ok(folder) } else { Err(Stop::Why(ELSEWHERE.into())) };
        let folder = self.enter(spot).and_then(same).map_err(|why| io::Error::other(format!("{} stays: {}", spot.at().display(), why.say())))?;
        #[cfg(unix)]
        let _ = fs::set_permissions(&folder.way, std::os::unix::fs::PermissionsExt::from_mode(0o700));
        let all = folder.list()?.collect::<io::Result<Vec<_>>>()?;
        // All that can go goes, and the first that can't is named.
        let mut done = Ok(());
        for (name, _) in all {
            done = done.and(self.delete(&folder.name(name)));
        }
        done?;
        fs::remove_dir(spot.path())
    }

    /// What a file looks like from outside. None: there is no such file.
    pub fn looks(&self, path: &Path) -> Result<Option<String>, Stop> {
        let spot = self.walk(path, true, false)?;
        Ok(fs::symlink_metadata(spot.path()).ok().filter(Metadata::is_file).map(|about| looks(&about, true)))
    }
}

/// Linux counts the time of a change in steps of some milliseconds. So a file that changed just before it is read can
/// change again during that without any sign of it. This long after a change, the next one shows.
const FRESH: Duration = Duration::from_millis(20);
const MOVING: &str = "it changes while it is read";

/// Only an ordinary file. Before it is opened too: a pipe of the owner's can break when somebody opens and closes it.
fn open_file(path: &Path, most: u64) -> Result<(File, Metadata), String> {
    let fine = |about: io::Result<Metadata>| match about.map_err(|e| e.to_string())? {
        about if about.is_dir() => Err("it is a folder".into()),
        about if !about.is_file() => Err("it is not an ordinary file".into()),
        about if about.len() > most => Err(format!("it is too big for this, with {} bytes", about.len())),
        about => Ok(about),
    };
    fine(fs::symlink_metadata(path))?;
    let mut open = OpenOptions::new();
    // It can have become a link since, or a pipe, and opening that would wait for ever.
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::custom_flags(&mut open, libc::O_NONBLOCK | libc::O_NOFOLLOW);
    let file = open.read(true).open(path).map_err(|e| e.to_string())?;
    let about = fine(file.metadata())?;
    Ok((file, about))
}

fn bytes(path: &Path) -> Result<Held, String> {
    let (file, before) = open_file(path, BIG)?;
    let fresh = before.modified().is_ok_and(|at| at.elapsed().is_ok_and(|age| age < FRESH));
    let mut bytes = Vec::new();
    (&file).take(BIG + 1).read_to_end(&mut bytes).map_err(|e| e.to_string())?;
    let after = file.metadata().map_err(|e| e.to_string())?;
    if fresh || looks(&before, false) != looks(&after, false) || bytes.len() as u64 != after.len() {
        return Err(MOVING.into());
    }
    #[cfg(unix)]
    let mode = std::os::unix::fs::MetadataExt::mode(&after) & 0o7777;
    #[cfg(not(unix))]
    let mode = 0u32;
    let rights = rights::of(&file);
    Ok(Held { mark: mark([&bytes[..], &mode.to_be_bytes(), &rights]), bytes: Some(bytes), mode, rights: Some(rights), ..Held::default() })
}

/// The access list, which can let others in where the permissions don't. Empty: there is none.
#[cfg(target_os = "macos")]
mod rights {
    use std::ffi::{c_char, c_int, c_void, CStr, CString};
    use std::fs::File;
    use std::io;
    use std::os::fd::AsRawFd;

    extern "C" {
        fn acl_get_fd(file: c_int) -> *mut c_void;
        fn acl_to_text(acl: *mut c_void, size: *mut isize) -> *mut c_char;
        fn acl_from_text(text: *const c_char) -> *mut c_void;
        fn acl_init(entries: c_int) -> *mut c_void;
        fn acl_set_fd(file: c_int, acl: *mut c_void) -> c_int;
        fn acl_free(what: *mut c_void) -> c_int;
    }

    pub fn of(file: &File) -> Vec<u8> {
        // Safe: the file is open, both results are looked at before they are used, and each is freed once.
        unsafe {
            let acl = acl_get_fd(file.as_raw_fd());
            if acl.is_null() {
                return Vec::new();
            }
            let text = acl_to_text(acl, std::ptr::null_mut());
            let is = if text.is_null() { b"unknown".to_vec() } else { CStr::from_ptr(text).to_bytes().to_vec() };
            acl_free(text.cast());
            acl_free(acl);
            is
        }
    }

    pub fn give(file: &File, is: &[u8]) -> io::Result<()> {
        let text = CString::new(is)?;
        // Safe: the text ends in a zero, and the list is looked at before it is used, and freed once.
        let done = unsafe {
            let acl = if is.is_empty() { acl_init(1) } else { acl_from_text(text.as_ptr()) };
            if acl.is_null() {
                return Err(io::Error::last_os_error());
            }
            let done = acl_set_fd(file.as_raw_fd(), acl);
            acl_free(acl);
            done
        };
        if done == 0 { Ok(()) } else { Err(io::Error::last_os_error()) }
    }
}

#[cfg(target_os = "linux")]
mod rights {
    use std::fs::File;
    use std::io;
    use std::os::fd::AsRawFd;

    const NAME: *const libc::c_char = c"system.posix_acl_access".as_ptr();

    pub fn of(file: &File) -> Vec<u8> {
        let mut is = vec![0u8; 65_536];
        // Safe: it writes at most the size given.
        let size = unsafe { libc::fgetxattr(file.as_raw_fd(), NAME, is.as_mut_ptr().cast(), is.len()) };
        is.truncate(size.max(0) as usize);
        is
    }

    pub fn give(file: &File, is: &[u8]) -> io::Result<()> {
        // Safe, both: the file is open, and the bytes are as many as it says.
        let done = if is.is_empty() { unsafe { libc::fremovexattr(file.as_raw_fd(), NAME) } } else { unsafe { libc::fsetxattr(file.as_raw_fd(), NAME, is.as_ptr().cast(), is.len(), 0) } };
        match io::Error::last_os_error() {
            why if done != 0 && !(is.is_empty() && matches!(why.raw_os_error(), Some(libc::ENODATA | libc::ENOTSUP))) => Err(why),
            _ => Ok(()),
        }
    }
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
mod rights {
    pub fn of(_: &std::fs::File) -> Vec<u8> {
        Vec::new()
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::time::Instant;

    fn place(name: &str) -> PathBuf {
        let place = std::env::temp_dir().canonicalize().unwrap().join(format!("xdive-way-{name}-{}", std::process::id()));
        fs::create_dir_all(&place).unwrap();
        place
    }

    /// From outside, only luck finds the moment between two changes that Linux gives the same time.
    #[test]
    fn what_changed_just_now_is_not_trusted_yet() {
        let place = place("fresh");
        let ways = Ways::new([].into_iter(), None);
        let first = |_| {
            fs::write(place.join("a"), "x").unwrap();
            bytes(&place.join("a")).is_err_and(|why| why == MOVING)
        };
        assert!((0..100).any(first));
        assert!(ways.held(&place.join("a")).unwrap().0.bytes.is_some(), "a moment later it is");
        fs::remove_dir_all(place).unwrap();
    }

    /// Somebody puts a link there after the look at it, and before it is opened. That moment is too short to hit from outside.
    #[test]
    fn nothing_is_opened_through_a_link() {
        let place = place("link");
        fs::create_dir_all(place.join("closed")).unwrap();
        fs::write(place.join("closed/a"), "x").unwrap();
        symlink(Path::new("closed"), &place.join("folder")).unwrap();
        symlink(Path::new("closed/a"), &place.join("file")).unwrap();
        std::thread::sleep(FRESH * 2);
        assert!(step(&place.join("closed")).is_ok() && step(&place.join("folder")).is_err());
        assert!(bytes(&place.join("closed/a")).is_ok() && bytes(&place.join("file")).is_err());
        // And a folder that was opened stays the same one, whatever gets its name.
        let ways = Ways::new([].into_iter(), None);
        let spot = ways.walk(&place.join("closed/a"), false, false).ok().unwrap();
        fs::rename(place.join("closed"), place.join("moved")).unwrap();
        fs::create_dir(place.join("closed")).unwrap();
        assert!(ways.itself(&spot).unwrap().bytes.is_some());
        fs::remove_dir_all(place).unwrap();
    }

    /// Between the look at it and opening it, a file can become a link or a pipe.
    #[test]
    fn what_turns_before_it_is_opened_is_not_opened() {
        let place = place("turns");
        let (at, new, end) = (place.join("at"), place.join("new"), Instant::now() + Duration::from_secs(1));
        ["mine", "secret", "at"].iter().for_each(|name| fs::write(place.join(name), "x").unwrap());
        assert!(std::process::Command::new("/usr/bin/mkfifo").arg(place.join("pipe")).status().unwrap().success());
        let secret = number(&fs::metadata(place.join("secret")).unwrap());
        let (say, said) = std::sync::mpsc::channel();
        std::thread::spawn({
            let at = at.clone();
            move || {
                let mut opened = Vec::new();
                while Instant::now() < end {
                    opened.extend(open_file(&at, BIG).map(|(_, about)| number(&about)));
                }
                say.send(opened)
            }
        });
        while Instant::now() < end {
            for name in ["mine", "secret", "pipe"] {
                if name == "secret" { symlink(Path::new(name), &new) } else { fs::hard_link(place.join(name), &new) }.unwrap();
                fs::rename(&new, &at).unwrap();
            }
        }
        let opened = said.recv_timeout(Duration::from_secs(20)).expect("it waits at the pipe");
        assert!(!opened.is_empty() && !opened.contains(&secret));
        fs::remove_dir_all(place).unwrap();
    }
}
