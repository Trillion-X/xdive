//! What starts by itself on this computer: look, compare two looks, and take away what came in between.
//!
//! Where to look, how to read it and how one entry is taken away are rows in `read-data/starts-*.json`, one file for
//! each system. The code knows a few ways of reading and no name of anything. Nothing it finds is ever run.
//!
//! - **It never makes the system ask the owner for a password or a permission.** What only an administrator can change is
//!   shown and never changed, and on a Mac nothing in Documents and the like is touched, also not through a link. For that,
//!   `way.rs` is the only file that touches a path.
//! - **The caller keeps the first look**, in memory and with `Starts::save` for after a restart. It holds the words of start-up
//!   files, which can have the owner's secrets in them. What goes to disk goes through the caller's `Seal`. One that does not
//!   open is an error, and then the owner has to hear that nobody knows what was there before.
//! - **Only a `Card` is for showing.** Nothing else here can be turned into JSON or printed. A card has no line that was there
//!   before, and of the values a job gets only the names: those can be the owner's secrets.
//! - **What can't be seen is said**: in `Look::cant_see`, and in `News::unsure` when a place could be read in only one of the
//!   two looks. No news with something in `unsure` is not "nothing was left". And a look with no news never means that
//!   nobody can read what is typed here: on Linux a password box stays away once somebody else had control (H12).
//! - **Taking away is all or nothing.** What was done until something failed is put back. What was taken away is kept until the
//!   owner undoes it or presses to forget it. It never ends a program of the owner's: what may be theirs goes on, and the
//!   answer says so.
//! - **No press waits for ever.** What a disk does not answer is left behind, and is in `Starts::unfinished` when it ends after all.
//! - Three moments are short and not closed. A folder can be moved into Documents after it was opened. The owner can save their
//!   schedule or a value for all programs between the last look and the change: then that change is lost. And on a disk that can't
//!   move something "only if nothing is there", what is saved in that moment is lost too.
//! - A value goes to the system's programs as a word on their command line, where others on this computer can see it for a
//!   moment.

#[path = "starts/read.rs"]
mod read;
#[path = "starts/registry.rs"]
mod registry;
#[path = "starts/rows.rs"]
mod rows;
#[path = "starts/take.rs"]
mod take;
#[path = "starts/way.rs"]
mod way;

use crate::disk;
use read::{clean, line, name_of, Reader, FOLDER};
pub use rows::Here;
use rows::{Facts, Rows};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::sync::mpsc::channel;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};
pub use take::Removed;
use way::{mark, path_text, text_path, Folder, Held, Spot, Ways};

/// The rows of each system. A test can use any of them on any system.
pub const MAC: &str = include_str!("../read-data/starts-mac.json");
pub const LINUX: &str = include_str!("../read-data/starts-linux.json");
pub const WINDOWS: &str = include_str!("../read-data/starts-windows.json");

/// The most of one file of our own. The biggest look there can be, with what JSON and base64 add, takes half of it.
const BOOK: u64 = 128 << 20;

/// How many added or removed lines of a file are shown.
const LINES: usize = 20;

/// The caller's own, with a key that no guest's program can use. `open` gives nothing for what `seal` did not make.
pub struct Seal {
    pub seal: Turn<Vec<u8>>,
    pub open: Turn<Option<Vec<u8>>>,
}

/// Makes something else out of these bytes.
pub type Turn<To> = Box<dyn Fn(&[u8]) -> To + Send + Sync>;

pub struct Starts(Arc<It>);

struct It {
    at: Arc<At>,
    /// A folder of the caller's own, for what was taken away. It stays open.
    kept: Arc<Folder>,
    seal: Seal,
    /// One change at a time.
    one: Mutex<()>,
    /// One of them did not end in its time, and goes on.
    stuck: AtomicBool,
}

/// The computer, and what to look at.
struct At {
    rows: Rows,
    here: Here,
    ways: Ways,
}

/// One thing that starts by itself, in words that may be shown.
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
pub struct Card {
    /// Of this very thing as it is now. After another change it is another one.
    pub id: String,
    /// What a person calls this kind of thing.
    pub kind: String,
    /// What it calls itself. Anybody can write anything there, so show `runs` and `place` with it.
    pub name: String,
    /// Empty when it was there before and was changed: then `added` says what is new in it.
    pub runs: String,
    pub place: String,
    /// It was there before, and is not what it was.
    pub changed: bool,
    /// Why it can't be read. It is there all the same.
    pub unreadable: Option<String>,
    /// There is no Remove for it, and this says why, and who can.
    pub by_hand: Option<String>,
    /// Lines that came. What went is only counted, because it can be a secret of the owner's.
    pub added: Vec<String>,
    pub removed: usize,
    /// What a person should know before trusting the name.
    pub notes: Vec<String>,
    /// Belongs to it and goes with it, such as the link that turns a service on.
    pub with: Vec<Card>,
}

#[derive(Clone, Default, Serialize, Deserialize)]
struct Entry {
    kind: String,
    name: String,
    runs: String,
    place: String,
    unreadable: Option<String>,
    by_hand: Option<String>,
    id: Id,
    /// The same mark in two looks means that nothing has changed.
    mark: String,
    content: Content,
    /// Its exact words, for the programs that take it away, and what else is known of it.
    facts: Facts,
}

#[derive(Clone, Default, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
struct Id {
    row: String,
    at: String,
    key: String,
}

/// What it takes to put it back.
#[derive(Clone, Default, Serialize, Deserialize)]
enum Content {
    File(Held),
    /// All of it is in the facts.
    #[default]
    Said,
    Registry(registry::Values),
}

/// Everything that starts by itself at one moment.
#[derive(Clone, Default)]
pub struct Look {
    when: u64,
    entries: Vec<Entry>,
    cant_see: Vec<String>,
    /// Each place that was looked at, what it is called, and why it could not be read.
    rows: BTreeMap<String, (String, Option<String>)>,
    /// Each folder, and where it really is.
    leads: BTreeMap<String, String>,
}

/// What is different from an earlier look.
#[derive(Default)]
pub struct News {
    /// New and changed ones.
    pub items: Vec<Item>,
    pub gone: Vec<Card>,
    /// Places that can't be compared, in words.
    pub unsure: Vec<String>,
}

/// Something new, for `Starts::remove`.
#[derive(Clone)]
pub struct Item {
    pub card: Card,
    entry: Entry,
    with: Vec<Item>,
}

impl News {
    /// Nothing to show. `unsure` is not asked here: say those too.
    pub fn is_empty(&self) -> bool {
        self.items.is_empty() && self.gone.is_empty()
    }
}

impl Entry {
    fn fact(&self, name: &str) -> Option<&str> {
        self.facts.get(name).map(String::as_str)
    }

    fn link(&self) -> Option<&str> {
        if let Content::File(held) = &self.content { held.link.as_deref() } else { None }
    }

    /// What it says, line by line, and what of each line may be shown.
    fn lines(&self) -> Vec<(String, String)> {
        let plain = |text: &str| text.lines().filter(|one| !one.trim().is_empty()).map(|one| (one.to_owned(), line(one, 200))).collect();
        match (&self.content, self.fact("with")) {
            _ if self.unreadable.is_some() => Vec::new(),
            (_, Some(with)) => {
                let mut all: Vec<_> = plain(self.fact("line").unwrap_or_default());
                all.extend(with.lines().map(|one| (one.to_owned(), format!("{}=…", clean(name_of(one), 200)))));
                all
            }
            (Content::File(held), _) => plain(&read::text(held.bytes.as_deref().unwrap_or_default())),
            (Content::Said, _) => plain(self.fact("text").unwrap_or_default()),
            (Content::Registry(values), _) => plain(&values.values().map(registry::words).collect::<Vec<_>>().join("\n")),
        }
    }

    /// Whether this job runs just what that file says. launchd gives every job a few values of its own, and `known` are the names
    /// of all that jobs had before.
    fn runs_as(&self, file: &Entry, known: &BTreeSet<&str>) -> bool {
        let says: BTreeMap<_, _> = file.fact("with").unwrap_or_default().lines().map(|one| (name_of(one), one)).collect();
        let fine = |one: &str| says.get(name_of(one)).map_or(known.contains(name_of(one)), |is| *is == one);
        self.fact("line") == file.fact("line") && self.fact("with").unwrap_or_default().lines().all(fine)
    }

    fn card(&self) -> Card {
        Card {
            id: mark([self.id.row.as_bytes(), self.id.at.as_bytes(), self.id.key.as_bytes(), self.mark.as_bytes()]),
            kind: self.kind.clone(),
            name: self.name.clone(),
            // A guest can link to anything, such as a private key. Where it leads is what counts.
            runs: match self.fact("real").filter(|_| self.link().is_some() && self.fact("line").is_none()) {
                Some(real) => format!("What is in {}", clean(real, 600)),
                None => self.runs.clone(),
            },
            place: self.place.clone(),
            unreadable: self.unreadable.clone(),
            by_hand: self.by_hand.clone(),
            ..Card::default()
        }
    }

    /// The card of something that was there before and was changed.
    fn changed(&self, was: &Entry) -> Card {
        let mut card = Card { changed: true, ..self.card() };
        // Another link can lead to anything, and its words are not for showing.
        if self.link().is_some() && self.link() != was.link() {
            return card;
        }
        card.runs = String::new();
        let (now, then) = (self.lines(), was.lines());
        if was.unreadable.is_none() {
            (card.added, card.removed) = (only_in(&now, &then), only_in(&then, &now).len());
            if card.added.len() > LINES {
                let more = card.added.len() - LINES;
                card.added.truncate(LINES);
                card.added.push(format!("… and {more} more lines"));
            }
        }
        if let (Content::File(now), Content::File(then)) = (&self.content, &was.content) {
            if now.bytes.is_some() && then.bytes.is_some() && (now.mode, &now.rights) != (then.mode, &then.rights) {
                card.notes.push("Who may read, change or run it is not the same as before.".into());
            }
        }
        if self.unreadable.is_none() && card.added.is_empty() && card.removed == 0 && card.notes.is_empty() {
            card.notes.push(match () {
                _ if was.unreadable.is_some() => "It could not be read before, so nobody knows what is new in it.",
                _ if now == then => "Something else in it was changed, such as when it runs.",
                _ => "The same lines are in another order now.",
            }.into());
        }
        card
    }

    /// Why it can't be taken away, if so. The same words on the card and from `Starts::remove`.
    fn by_hand(&self, was: Option<&Entry>, now: &Look, before: &Look) -> Option<String> {
        if self.by_hand.is_some() {
            return self.by_hand.clone();
        }
        let elsewhere = |what: &str, now: &str, then: &str| Some(format!("{what} leads to {} now, and led to {} before. One of them may be yours, so look at both. We leave it alone.", clean(now, 600), clean(then, 600)));
        let Content::File(held) = &self.content else { return None };
        let folder = text_path(&self.id.at).parent().map(path_text).unwrap_or_default();
        if let (Some(now), Some(then)) = (now.leads.get(&folder), before.leads.get(&folder)) {
            if now != then {
                return elsewhere(&folder, now, then);
            }
        }
        let Content::File(old) = &was?.content else { return None };
        let same_link = old.link == held.link;
        match (self.fact("real"), was?.fact("real")) {
            (Some(now), Some(then)) if same_link && now != then => return elsewhere(&self.place, now, then),
            _ => {}
        }
        (old.bytes.is_none() && (same_link || old.link.is_none())).then(|| "We could not keep what it was before, so we can't put that back.".into())
    }
}

/// Whether this look could not see something: its place, or the folder it is in.
fn blind(index: &BTreeMap<&Id, &Entry>, look: &Look, id: &Id) -> bool {
    let folder = |at: &Path| index.contains_key(&Id { row: id.row.clone(), at: path_text(at), key: FOLDER.into() });
    look.rows.get(&id.row).is_none_or(|(_, why)| why.is_some()) || text_path(&id.at).ancestors().skip(1).any(folder)
}

impl Look {
    fn index(&self) -> BTreeMap<&Id, &Entry> {
        self.entries.iter().map(|one| (&one.id, one)).collect()
    }

    /// What this look does not show, in words.
    pub fn cant_see(&self) -> &[String] {
        &self.cant_see
    }

    /// When it was, in milliseconds since 1970. A guest can put an older sealed file in the place of a newer one, so compare
    /// this with what you know.
    pub fn when(&self) -> u64 {
        self.when
    }

    /// What came, changed and went since that earlier look.
    pub fn since(&self, before: &Look) -> News {
        let (now, then) = (self, before);
        let (mut news, mut unsure) = (News::default(), BTreeSet::new());
        let not_before = |kind: &str| format!("{kind}: this was not read before, so what is new there is not known.");
        for (row, (kind, why)) in &now.rows {
            match (then.rows.get(row).map(|(_, why)| why), why) {
                (Some(None), Some(why)) => drop(unsure.insert(format!("{kind}: this could be read before, and now it can't. {why}."))),
                (Some(None), None) | (Some(Some(_)), Some(_)) => {}
                _ => drop(unsure.insert(not_before(kind))),
            }
        }
        let (here, there) = (now.index(), then.index());
        let mut names: BTreeMap<String, Vec<&Entry>> = BTreeMap::new();
        then.entries.iter().for_each(|one| names.entry(one.name.to_lowercase()).or_default().push(one));
        let known: BTreeSet<_> = then.entries.iter().filter_map(|one| one.fact("with")).flat_map(str::lines).map(name_of).collect();
        for entry in &now.entries {
            if blind(&there, then, &entry.id) {
                unsure.insert(not_before(&entry.kind));
                continue;
            }
            let was = there.get(&entry.id).copied();
            let same = was.is_some_and(|was| was.mark == entry.mark);
            let program = same && was.is_some_and(|was| was.fact("looks") != entry.fact("looks"));
            // Only something that was off before, and is not now, starts anything new.
            if entry.fact("off").is_some_and(|off| was.is_none_or(|was| was.fact("state") != Some(off)) || entry.fact("state") == Some(off)) {
                continue;
            }
            // A job that is loaded now, out of a file of the owner's that is the same as before.
            let is_file = |one: &&&Entry| matches!((&one.content, &entry.content), (Content::File(_), Content::Said)) && one.fact("path") == entry.fact("of");
            let owners = entry.fact("of").filter(|_| was.is_none()).and_then(|_| here.values().find(is_file)).filter(|one| there.get(&one.id).is_some_and(|was| was.mark == one.mark));
            if (same && !program) || owners.is_some_and(|one| entry.runs_as(one, &known)) {
                continue;
            }
            let mut card = match was {
                Some(_) if program => Card { changed: true, runs: String::new(), ..entry.card() },
                Some(was) => entry.changed(was),
                None => entry.card(),
            };
            card.by_hand = entry.by_hand(was, now, then);
            if owners.is_some() {
                card.by_hand = Some("The file it belongs to is yours, but it runs something else than that file says. Log out and in again to end it.".into());
            }
            if program {
                card.notes.push("What it starts was changed, or is another one now.".into());
                card.by_hand = Some("We keep no copy of programs. If this wasn't you or an update, install it again, or take away what starts it.".into());
            }
            if card.changed && card.by_hand.is_none() && (matches!(entry.content, Content::File(_)) || entry.fact("whole").is_some()) {
                card.notes.push("Remove puts the whole file back to how it was at the start. Lines you added since go too.".into());
            }
            if entry.fact("path").is_some_and(|path| matches!(entry.content, Content::Said) && entry.fact("leads") != Some(path)) {
                card.notes.push("If you remove it, it is not started again, also not by Undo, and one of yours by this name neither: the way to its file has a link in it, or leads where we don't go. Log in again for that.".into());
            }
            if let Some(other) = names.get(&entry.name.to_lowercase()).filter(|_| was.is_none()).and_then(|all| all.iter().find(|one| one.id != entry.id)) {
                card.notes.push(format!("It has the same name as something that was here before, in {}.", other.place));
            }
            if odd(&entry.name) {
                card.notes.push("Its name has letters that can't be seen, or that only look like others.".into());
            }
            news.items.push(Item { card, entry: entry.clone(), with: Vec::new() });
        }
        for entry in then.entries.iter().filter(|one| !here.contains_key(&one.id) && one.id.key != FOLDER && one.fact("off").is_none()) {
            if !blind(&here, now, &entry.id) {
                news.gone.push(Card { runs: String::new(), ..entry.card() });
            } else if now.rows.get(&entry.id.row).is_some_and(|(_, why)| why.is_none()) {
                unsure.insert(format!("{}: a folder there could be read before, and now it can't.", entry.kind));
            }
        }
        news.unsure = unsure.into_iter().collect();
        news.fold();
        news
    }
}

/// What may be shown of the lines of the first that the second has not, or has less often.
fn only_in(all: &[(String, String)], other: &[(String, String)]) -> Vec<String> {
    let mut count = BTreeMap::new();
    other.iter().for_each(|(line, _)| *count.entry(line).or_insert(0) += 1);
    let new = all.iter().filter(|(line, _)| {
        let left = count.entry(line).or_insert(0);
        *left -= 1;
        *left < 0
    });
    new.map(|(_, shown)| shown.clone()).collect()
}

/// Letters of ours next to ones from alphabets that have the same shapes: "Sаfari" with a Russian а.
fn odd(name: &str) -> bool {
    let twins = |letter| matches!(letter, '\u{370}'..='\u{58f}' | '\u{13a0}'..='\u{13ff}' | '\u{2100}'..='\u{214f}' | '\u{ff00}'..='\u{ffef}' | '\u{1d400}'..='\u{1d7ff}');
    name.contains("\\u{") || (name.chars().any(|letter| letter.is_ascii_alphabetic()) && name.chars().any(twins))
}

impl News {
    /// One thing is one item: what only belongs to another new or changed one goes with it.
    fn fold(&mut self) {
        let mut all: Vec<Option<Item>> = std::mem::take(&mut self.items).into_iter().map(Some).collect();
        for n in 0..all.len() {
            let Some(part) = all[n].take_if(|item| item.entry.fact("of").is_some()) else { continue };
            let (of, place) = (part.entry.fact("of"), part.entry.place.len());
            // Of two links to one thing, the one in the outer folder is it.
            let said = matches!(part.entry.content, Content::Said);
            let is = |item: &Item| ["real", "label", "path"].iter().any(|what| item.entry.fact(what) == of) && match &item.entry.content {
                // The file of a job can be a link itself.
                Content::File(_) if said => true,
                _ => item.entry.fact("of").is_none() || item.entry.place.len() < place,
            };
            match all.iter_mut().flatten().find(|item| is(item)) {
                Some(to) => {
                    to.card.by_hand = to.card.by_hand.take().or(part.card.by_hand.clone());
                    to.card.with.push(part.card.clone());
                    to.with.push(part);
                }
                None => all[n] = Some(part),
            }
        }
        self.items = all.into_iter().flatten().collect();
    }
}

impl Item {
    /// With all that belongs to it, that first.
    fn parts(&self) -> Vec<&Item> {
        self.with.iter().flat_map(Item::parts).chain([self]).collect()
    }
}

impl Starts {
    /// This computer. `kept` is a folder of the caller's own, for what is taken away.
    pub fn here(kept: PathBuf, seal: Seal) -> Result<Self, String> {
        let rows = if cfg!(windows) { WINDOWS } else if cfg!(target_os = "macos") { MAC } else { LINUX };
        Self::with(rows, Here::this(), kept, seal)
    }

    pub fn with(rows: &str, here: Here, kept: PathBuf, seal: Seal) -> Result<Self, String> {
        let rows: Rows = serde_json::from_str(rows).map_err(|e| format!("the rows can't be read: {e}"))?;
        let ways = Ways::new(rows.closed.iter().filter_map(|(form, words)| Some((here.path(form).ok()?, words.clone()))), here.path("~").ok());
        let kept = std::path::absolute(&kept).map_err(|e| e.to_string())?;
        let ways = ways.with(&kept);
        let kept = ways.ours(&kept).map_err(|why| format!("{}: {why}", kept.display()))?;
        Ok(Self(Arc::new(It { at: Arc::new(At { rows, here, ways }), kept, seal, one: Mutex::default(), stuck: AtomicBool::default() })))
    }

    pub fn look(&self) -> Look {
        self.0.look_at(None)
    }

    /// For after a restart. The file is the caller's own, wherever it lies.
    pub fn save(&self, look: &Look, path: &Path) -> Result<(), String> {
        self.0.seal(&self.0.callers(path)?, "look", &(look.when, &look.entries, &look.cant_see, &look.rows, &look.leads))
    }

    /// An error means: nobody knows what was here before. Say so, and never take a new look for the old one.
    pub fn open(&self, path: &Path) -> Result<Look, String> {
        let look = self.0.callers(path).ok().and_then(|path| self.0.unseal(&path, "look"));
        let (when, entries, cant_see, rows, leads) = look.ok_or("The earlier look is not there, or somebody changed it. So nobody can say what is new.")?;
        Ok(Look { when, entries, cant_see, rows, leads })
    }
}

impl It {
    fn callers(&self, path: &Path) -> Result<Spot, String> {
        let path = std::path::absolute(path).map_err(|e| e.to_string())?;
        self.at.ways.with(&path).walk(&path, false, false).map_err(|why| format!("{}: {}", path.display(), why.say()))
    }

    /// Only these rows. None: all of them. Each is read on a thread of its own, because a disk that does not answer can't be
    /// stopped, only left behind.
    fn look_at(&self, only: Option<&BTreeSet<String>>) -> Look {
        let when = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map_or(0, |since| since.as_millis() as u64);
        let mut saw = Look { when, cant_see: self.at.rows.cant_see.clone(), ..Look::default() };
        let until = Instant::now() + self.at.here.patience;
        let wanted: Vec<_> = (0..self.at.rows.rows.len()).filter(|n| only.is_none_or(|only| only.contains(&self.at.rows.rows[*n].id))).collect();
        let (mut idle, mut room) = (None, read::ALL);
        for (done, n) in wanted.iter().copied().enumerate() {
            // A quarter of what is left, so that a slow system has time and nobody can take all of it. The last ones share evenly.
            let share = until.saturating_duration_since(Instant::now()) / (wanted.len() - done).min(4) as u32;
            let mut reader = idle.take().unwrap_or_else(|| Reader::new(Arc::clone(&self.at), room));
            reader.until = Instant::now() + share;
            let (say, said) = channel();
            std::thread::spawn(move || {
                let why = reader.row(n).err().map(|why| clean(&why, 300));
                let _ = say.send((why, reader));
            });
            let row = &self.at.rows.rows[n];
            // A moment more, so that it can say itself what took so long.
            let why = match said.recv_timeout(share + Duration::from_secs(1)) {
                Ok((why, mut reader)) => {
                    saw.entries.append(&mut reader.found);
                    saw.leads.append(&mut reader.leads);
                    reader.says.drain(..).for_each(|words| if !saw.cant_see.contains(&words) { saw.cant_see.push(words) });
                    room = reader.room;
                    idle = Some(reader);
                    why
                }
                Err(_) => Some("there was no time left to look".into()),
            };
            saw.cant_see.extend(why.as_ref().map(|why| format!("{}: {why}.", row.kind)));
            saw.rows.insert(row.id.clone(), (row.kind.clone(), why));
        }
        saw
    }

    /// What it is stands in it, so that one sealed file can't take the place of another.
    fn seal(&self, spot: &Spot, what: &str, is: &impl Serialize) -> Result<(), String> {
        let text = format!("{what}\n{}", serde_json::to_string(is).map_err(|e| e.to_string())?);
        let sealed = (self.seal.seal)(text.as_bytes());
        if sealed.len() as u64 > BOOK {
            return Err("There is too much to write down.".into());
        }
        spot.write(&sealed).map_err(|e| format!("{}: {e}", spot.at().display()))
    }

    fn unseal<T: DeserializeOwned>(&self, spot: &Spot, what: &str) -> Option<T> {
        let text = (self.seal.open)(&spot.read(BOOK).ok()?)?;
        serde_json::from_slice(text.strip_prefix(what.as_bytes())?.strip_prefix(b"\n")?).ok()
    }
}
