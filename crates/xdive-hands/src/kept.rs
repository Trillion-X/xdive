use crate::files::{like, pour};
use crate::{lock, Out, Work};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// What each kept version is counted as on top of its size, so that a million tiny ones can't pile up either.
const EACH: u64 = 4_096;

/// How many of them are measured again each time. One can grow, because a program that had the old file open goes on
/// writing into it.
const AGAIN: usize = 100;

/// Old versions, in a folder of the caller's own: `<number>.json` says what one was, `<number>.old` is the file, and
/// `<number>.last` is the highest number ever given. They outlive a restart.
pub(crate) struct Kept {
    folder: PathBuf,
    /// How many bytes may be kept.
    pub limit: u64,
    book: Mutex<Book>,
}

#[derive(Default)]
struct Book {
    /// By number, so the oldest comes first.
    all: BTreeMap<u64, One>,
    /// How much each one keeps, and which. Added up once, because with many small ones it takes long.
    each: BTreeMap<Option<String>, (u64, BTreeSet<u64>)>,
    total: u64,
    last: u64,
    /// The last one that was measured again.
    measured: u64,
}

#[derive(Clone)]
struct One {
    /// With `EACH`.
    bytes: u64,
    under: Option<String>,
}

impl Book {
    fn add(&mut self, number: u64, one: One) {
        let (bytes, numbers) = self.each.entry(one.under.clone()).or_default();
        *bytes += one.bytes;
        numbers.insert(number);
        self.total += one.bytes;
        self.all.insert(number, one);
    }

    fn remove(&mut self, number: u64) -> Option<One> {
        let one = self.all.remove(&number)?;
        let (bytes, numbers) = self.each.get_mut(&one.under)?;
        *bytes -= one.bytes;
        numbers.remove(&number);
        if numbers.is_empty() {
            self.each.remove(&one.under);
        }
        self.total -= one.bytes;
        Some(one)
    }

    /// The oldest of whoever has the most, so nobody can push out what somebody with less has kept.
    fn first_to_go(&self) -> Option<u64> {
        self.each.values().max_by_key(|(bytes, _)| *bytes)?.1.first().copied()
    }

    /// Whether this one would still be there after making room for it, when everybody else may keep as much as it takes.
    fn fits(&self, one: &One, limit: u64) -> bool {
        let others = self.each.iter().filter(|(under, _)| **under != one.under);
        others.map(|(_, (bytes, _))| one.bytes.min(*bytes)).sum::<u64>() + one.bytes <= limit
    }
}

#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct Was {
    pub path: String,
    /// False: there was no file, so undoing means taking the new one away.
    pub there: bool,
    /// The key of the guest whose ask replaced it. None: the owner's own side.
    pub guest: Option<String>,
    /// Whose yes that was under. All who use one yes share one part of the room.
    pub under: Option<String>,
}

/// A version that is only kept once the new file has taken its place. Until then it goes away by itself.
pub(crate) struct Waiting<'a> {
    kept: &'a Kept,
    pub number: u64,
    one: One,
    landed: bool,
}

impl Kept {
    pub fn open(folder: PathBuf, limit: u64) -> io::Result<Self> {
        let mut make = fs::DirBuilder::new();
        make.recursive(true);
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(&mut make, 0o700);
        make.create(&folder)?;
        let kept = Self { folder, limit, book: Mutex::default() };
        let mut numbers: BTreeMap<u64, Vec<PathBuf>> = BTreeMap::new();
        for entry in fs::read_dir(&kept.folder)? {
            let path = entry?.path();
            if let Some(number) = path.file_stem().and_then(|name| name.to_str()?.parse().ok()) {
                numbers.entry(number).or_default().push(path);
            }
        }
        let mut book = lock(&kept.book);
        book.last = numbers.keys().last().copied().unwrap_or(0);
        for (number, files) in numbers {
            let old = fs::metadata(kept.at(number, "old")).ok();
            match kept.was(number).filter(|was| was.there == old.is_some()) {
                Some(was) => book.add(number, One { bytes: old.map_or(0, |old| old.len()) + EACH, under: was.under }),
                // Half of one, after a crash. The highest number stays, so that it is never given again.
                None => files.iter().filter(|path| *path != &kept.at(book.last, "last")).for_each(|path| drop(fs::remove_file(path))),
            }
        }
        if book.last > 0 {
            File::create(kept.at(book.last, "last"))?;
        }
        drop(book);
        Ok(kept)
    }

    fn at(&self, number: u64, kind: &str) -> PathBuf {
        self.folder.join(format!("{number}.{kind}"))
    }

    fn was(&self, number: u64) -> Option<Was> {
        serde_json::from_slice(&fs::read(self.at(number, "json")).ok()?).ok()
    }

    /// Never the same number twice, so that one can't come to mean another file.
    fn number(&self) -> io::Result<u64> {
        let mut book = lock(&self.book);
        let number = book.last + 1;
        File::create(self.at(number, "last"))?;
        let _ = fs::remove_file(self.at(book.last, "last"));
        book.last = number;
        Ok(number)
    }

    /// None: it does not fit in what this guest may keep.
    pub fn keep(&self, work: &Work, path: &Path, there: bool) -> Result<Option<Waiting<'_>>, Out> {
        let failed = |e: io::Error| Out::Failed(format!("The old {} could not be kept, so nothing was changed: {e}", path.display()));
        let bytes = if there { fs::metadata(path).map_err(failed)?.len() } else { 0 };
        let number = self.number().map_err(failed)?;
        let (guest, under) = work.from.as_ref().map(|from| (from.key.clone(), from.under.clone())).unzip();
        let one = One { bytes: bytes + EACH, under: under.clone() };
        if !lock(&self.book).fits(&one, self.limit) {
            return Ok(None);
        }
        let waiting = Waiting { kept: self, number, one, landed: false };
        let old = self.at(number, "old");
        if there && !linked(path, &old) {
            let mut from = File::open(path).map_err(failed)?;
            let mut to = File::create_new(&old).map_err(failed)?;
            pour(work, &mut from, &mut to, u64::MAX)?;
            like(path, &old, &to, true).map_err(failed)?;
        }
        let name = path.to_str().ok_or_else(|| failed(io::Error::other("its name is not text")))?;
        let was = serde_json::to_vec(&Was { path: name.into(), there, guest, under }).map_err(|e| failed(e.into()))?;
        fs::write(self.at(number, "json"), was).map_err(failed)?;
        Ok(Some(waiting))
    }

    /// What it was, and the old file, if there was one.
    pub fn find(&self, number: u64) -> Option<(Was, Option<PathBuf>)> {
        lock(&self.book).all.get(&number)?;
        let was = self.was(number)?;
        let old = was.there.then(|| self.at(number, "old"));
        Some((was, old))
    }

    fn remove(&self, number: u64) {
        let _ = fs::remove_file(self.at(number, "json"));
        let _ = fs::remove_file(self.at(number, "old"));
    }

    /// Lets go of the oldest until the rest fits.
    pub fn trim(&self) {
        let mut book = lock(&self.book);
        let again: Vec<u64> = book.all.range(book.measured + 1..).map(|(number, _)| *number).take(AGAIN).collect();
        book.measured = if again.len() < AGAIN { 0 } else { again[AGAIN - 1] };
        for number in again {
            // Without an old file there is nothing to measure.
            let Ok(old) = fs::metadata(self.at(number, "old")) else { continue };
            if let Some(one) = book.remove(number) {
                book.add(number, One { bytes: old.len() + EACH, ..one });
            }
        }
        let mut gone = Vec::new();
        while let Some(number) = book.first_to_go().filter(|_| book.total > self.limit) {
            book.remove(number);
            gone.push(number);
        }
        // Nobody has to wait for this.
        drop(book);
        gone.into_iter().for_each(|number| self.remove(number));
    }
}

impl Waiting<'_> {
    pub fn landed(mut self) {
        self.landed = true;
        lock(&self.kept.book).add(self.number, self.one.clone());
    }
}

impl Drop for Waiting<'_> {
    fn drop(&mut self) {
        if !self.landed {
            self.kept.remove(self.number);
        }
    }
}

/// On the same disk the old file itself is kept, under a second name, which takes no time and no room. Not when it
/// already has several names: a change through one of those would change what is kept.
#[cfg(unix)]
fn linked(path: &Path, old: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    fs::metadata(path).is_ok_and(|about| about.nlink() == 1) && fs::hard_link(path, old).is_ok()
}

#[cfg(not(unix))]
fn linked(_: &Path, _: &Path) -> bool {
    false
}
