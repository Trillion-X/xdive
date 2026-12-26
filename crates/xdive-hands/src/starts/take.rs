//! Takes one entry away, or puts back what it was, and undoes that. Every step is written down before it is done.

use super::read::{clean, shown};
use super::registry::{self, Value};
use super::rows::{Facts, Row, Way};
use super::way::{path_text, random, text_path, Held, Spot};
use super::{blind, Content, Entry, Id, It, Item, Look, Starts};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::io::{self, ErrorKind};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
use std::sync::mpsc::{sync_channel, RecvTimeoutError::Disconnected};
use std::sync::{Arc, TryLockError};
use std::time::{Duration, Instant};

const AGAIN: &str = "It changed again since it was shown. Nothing was done. Look again first.";
const NEWER: &str = "Something newer is in its place, so that was left as it is now.";
const SLOW: &str = "That disk doesn't answer. What was begun goes on by itself when it does. Look again then.";

/// It is gone, or is what it was before.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Removed {
    /// For `Starts::undo` and `Starts::forget`, also after a restart.
    pub undo: u64,
    /// What the owner should still know, such as that something goes on until it ends.
    pub says: Vec<String>,
}

/// One step, and all it takes to undo it. Files that came out are kept as `<number>.<step>`. All marks are of what stands at
/// the path itself.
#[derive(Clone, Serialize, Deserialize)]
enum Step {
    /// `put` took the place of `out`, or nothing did. On the way both have a `hidden` name in the same folder.
    File { row: String, at: String, out: String, put: Option<String>, name: String },
    Registry { key: String, name: String, was: Option<Value>, put: Option<Value> },
    /// A program took away what these facts say (`out`), or put it there. `left` is the mark of what is there after that.
    Run { id: Id, facts: Facts, mark: String, out: bool, left: Option<String> },
}

/// Where the old one goes, and where the new one is made, before it takes its place.
fn hidden(at: &Spot, name: &str) -> (Spot, Spot) {
    (at.beside(format!("{name}-old")), at.beside(format!("{name}-new")))
}

fn about(path: &Path) -> impl Fn(io::Error) -> String + '_ {
    let locked = if cfg!(target_os = "macos") {
        " It or its folder is locked. In Finder, choose Get Info, take off the tick at Locked, give yourself Read & Write, and press again."
    } else {
        " You may not change it or its folder. Give yourself the right to, and press again."
    };
    move |e| match e.kind() {
        ErrorKind::AlreadyExists => NEWER.into(),
        ErrorKind::PermissionDenied => format!("{}: {e}.{locked}", shown(path)),
        _ => format!("{}: {}.", shown(path), clean(&e.to_string(), 600)),
    }
}

type Todo<'a> = Vec<(&'a Row, Entry, Option<Entry>)>;

impl Starts {
    /// Takes one new entry away, or puts a changed one back to what it was in `before`, with all that belongs to it.
    /// Refused when it was there before and has not changed, and when it changed again since it was shown.
    pub fn remove(&self, before: &Look, item: &Item) -> Result<Removed, String> {
        let (before, item) = (before.clone(), item.clone());
        self.press(move |it| it.remove(&before, &item))
    }

    /// Undoes one removal: what was taken away is back, and starts by itself again.
    pub fn undo(&self, number: u64) -> Result<(), String> {
        self.press(move |it| it.undo(number)).map(drop)
    }

    /// Deletes what is kept under this number for good. Only the owner's own press may do this.
    pub fn forget(&self, number: u64) -> Result<(), String> {
        self.press(move |it| it.forget(number)).map(drop)
    }

    /// Removals that nobody was told the end of, because of a crash or a disk that did not answer in time, and Undos that
    /// stopped halfway. Ask at the start, and offer Undo and Forget for each.
    pub fn unfinished(&self) -> Result<Vec<u64>, String> {
        let books = self.0.names()?.into_iter().filter(|(_, what)| what == "json").map(|(number, _)| number);
        Ok(books.filter(|number| self.0.book(*number).is_none_or(|(told, _)| !told)).collect())
    }

    /// One press at a time, each on a thread of its own, because a disk that does not answer can't be stopped, only left behind.
    /// Until it is over, every other press hears the same at once.
    fn press(&self, work: impl FnOnce(&It) -> Result<Removed, String> + Send + 'static) -> Result<Removed, String> {
        if self.0.stuck.load(SeqCst) && matches!(self.0.one.try_lock(), Err(TryLockError::WouldBlock)) {
            return Err(SLOW.into());
        }
        self.0.stuck.store(false, SeqCst);
        // Without room in it: what is sent is then taken, or nobody waits for it any more.
        let ((say, said), left, it) = (sync_channel(0), Arc::new(AtomicBool::new(false)), Arc::clone(&self.0));
        std::thread::spawn({
            let left = Arc::clone(&left);
            move || {
                let _one = crate::lock(&it.one);
                if !left.load(SeqCst) {
                    let done = work(&it);
                    let number = done.as_ref().map(|done| done.undo).ok();
                    if let (Ok(()), Some((_, steps))) = (say.send(done), number.and_then(|number| it.book(number))) {
                        let _ = it.save_steps(number.unwrap_or_default(), true, &steps);
                    }
                }
            }
        });
        let done = said.recv_timeout(self.0.at.here.patience);
        // Then it is written down that somebody was told, and the thread ends.
        let over = done.is_ok() && matches!(said.recv_timeout(self.0.at.here.patience), Err(Disconnected));
        left.store(!over, SeqCst);
        self.0.stuck.store(!over, SeqCst);
        done.unwrap_or_else(|_| Err(SLOW.into()))
    }
}

impl It {
    fn remove(&self, before: &Look, item: &Item) -> Result<Removed, String> {
        let parts = item.parts();
        let rows: BTreeSet<String> = parts.iter().map(|part| part.entry.id.row.clone()).collect();
        let now = self.look_at(Some(&rows));
        let (here, there) = (now.index(), before.index());
        let (mut todo, mut says) = (Todo::new(), Vec::new());
        for part in &parts {
            let entry = &part.entry;
            if let Some(why) = &part.card.by_hand {
                return Err(why.clone());
            }
            if blind(&here, &now, &entry.id) || blind(&there, before, &entry.id) {
                return Err(format!("{}: this can't be read, so it can't be compared. Nothing was done.", entry.kind));
            }
            let Some(live) = here.get(&entry.id) else { continue };
            let was = there.get(&entry.id).copied();
            if was.is_some_and(|was| was.mark == live.mark) {
                if entry.mark == live.mark {
                    return Err("This was there before, and has not changed. Nothing was done.".into());
                }
                continue;
            }
            if live.mark != entry.mark {
                return Err(AGAIN.into());
            }
            if let Some(why) = live.by_hand(was, &now, before) {
                return Err(why);
            }
            let row = self.row(&entry.id.row)?;
            let again = was.filter(|was| self.straight(row, was).is_ok());
            if was.is_some() && again.is_none() {
                says.push("Yours is not started again now. Log in again for that.".into());
            }
            todo.push((row, (*live).clone(), again.cloned()));
        }
        if todo.is_empty() {
            return Err("It is already gone.".into());
        }
        let number = self.number()?;
        let mut steps = Vec::new();
        let done = self.take(number, &todo, &mut steps, &mut says).and_then(|()| self.check(&rows, &todo, &steps));
        if let Err(why) = done {
            return Err(match self.back(number, &mut steps) {
                Ok(()) => why,
                Err(e) => format!("{why} Not all of it could be put back: {e} Undo number {number} tries again."),
            });
        }
        says.dedup();
        Ok(Removed { undo: number, says })
    }

    fn row(&self, id: &str) -> Result<&Row, String> {
        self.at.rows.rows.iter().find(|row| row.id == id).ok_or_else(|| "Nobody knows this kind of thing here.".into())
    }

    /// First what programs take away, then files, and then what programs put back: a job of the owner's is loaded again out of
    /// its old file. Undone from the end, that is right as well.
    fn take(&self, number: u64, todo: &Todo, steps: &mut Vec<Step>, says: &mut Vec<String>) -> Result<(), String> {
        let run = |one: &Entry, out, left| Step::Run { id: one.id.clone(), facts: one.facts.clone(), mark: one.mark.clone(), out, left };
        let said = || todo.iter().filter_map(|(row, live, was)| Some((row, row.take.as_ref()?, live, was.as_ref())));
        for (row, take, live, was) in said() {
            let old = was.filter(|_| take.replaces);
            self.write_down(number, steps, run(live, true, old.map(|was| was.mark.clone())))?;
            if old.is_none() {
                self.tell(row, live, false)?;
                says.extend(self.straight(row, live).err().map(|why| format!("Undo can't start it again. {why}")));
            }
        }
        for (row, live, was) in todo.iter().filter(|(row, ..)| row.take.is_none()) {
            self.take_one(number, row, live, was.as_ref(), steps)?;
        }
        for (row, take, _, was) in said() {
            let Some(was) = was else { continue };
            if !take.replaces {
                self.write_down(number, steps, run(was, false, None))?;
            }
            self.tell(row, was, true)?;
        }
        self.after(todo.iter().map(|(row, ..)| row.id.as_str()));
        for (row, live, was) in todo {
            // The link that turned it on has nothing of its own to say.
            let part = live.fact("of").is_some_and(|of| todo.iter().any(|(_, one, _)| one.fact("of").is_none() && one.fact("real") == Some(of)));
            if !part && !self.stop(row, live, was.is_none()) {
                says.extend(row.goes_on.clone());
            }
        }
        Ok(())
    }

    /// Tells the system's own program to take something away, or to put it there.
    fn tell(&self, row: &Row, one: &Entry, back: bool) -> Result<(), String> {
        let take = row.take.as_ref().ok_or("We don't know how to do this.")?;
        if back {
            self.straight(row, one)?;
        }
        let mut facts = one.facts.clone();
        let file = self.kept.name("text");
        if let Some(text) = facts.get("text") {
            // The line break at the very end was cut off, and `crontab` wants one.
            file.write(format!("{text}\n").as_bytes()).map_err(about(&file.at()))?;
            // That program finds it by its name, and somebody can have put another folder there.
            if self.at.ways.own(&self.there(&path_text(&file.at()), false)?) != self.at.ways.own(&file) {
                return Err(AGAIN.into());
            }
            facts.insert("text_file".into(), file.at().to_str().ok_or("its place is not text")?.into());
        }
        let done = self.ask(if back { &take.back } else { &take.run }, &facts);
        let _ = self.at.ways.delete(&file);
        done?;
        // It can need a moment to end, and until then the same can't be put there again.
        if !back {
            wait_until(|| self.live(&one.id).ok().flatten().is_none_or(|now| now.mark != one.mark));
        }
        Ok(())
    }

    /// Whether the file that `back` would load can be read, without a link on the way to it: the system's program opens it by its
    /// name, and somebody could turn that link in the same moment.
    fn straight(&self, row: &Row, one: &Entry) -> Result<(), String> {
        let loads = row.take.as_ref().is_some_and(|take| take.back.iter().any(|word| word == "{path}"));
        let Some(path) = one.fact("path").filter(|_| loads) else { return Ok(()) };
        match self.at.ways.itself(&self.there(path, false)?) {
            Some(Held { why: Some(why), .. }) => Err(format!("{}: {why}.", shown(Path::new(path)))),
            Some(Held { link: Some(_), .. }) => Err(format!("{} is a link.", shown(Path::new(path)))),
            _ => Ok(()),
        }
    }

    fn ask(&self, form: &[String], facts: &Facts) -> Result<Option<Vec<u8>>, String> {
        self.at.here.run(&self.at.here.command(form, facts)?, Instant::now() + self.at.here.patience)
    }

    /// What is there now under the name of this one.
    fn live(&self, id: &Id) -> Result<Option<Entry>, String> {
        let now = self.look_at(Some(&[id.row.clone()].into()));
        let found = now.index().get(id).copied().cloned();
        if blind(&now.index(), &now, id) { Err("Its place can't be read now, so nothing was done.".into()) } else { Ok(found) }
    }

    fn take_one(&self, number: u64, row: &Row, live: &Entry, was: Option<&Entry>, steps: &mut Vec<Step>) -> Result<(), String> {
        match (&live.content, was.map(|was| &was.content)) {
            (Content::File(it), None) => self.swap(number, row, live.fact("at").ok_or(AGAIN)?, &it.own(), None, steps),
            (Content::File(it), Some(Content::File(then))) => {
                let mut now = live.clone();
                if it.link != then.link {
                    self.swap(number, row, live.fact("at").ok_or(AGAIN)?, &it.own(), Some(then), steps)?;
                    if then.link.is_none() {
                        return Ok(());
                    }
                    // The old link is back. What it leads to can have been changed as well.
                    now = self.live(&live.id)?.ok_or(AGAIN)?;
                }
                let real = now.fact("real").filter(|real| was.and_then(|was| was.fact("real")) == Some(*real));
                match (&now.content, then.link.is_some()) {
                    _ if was.is_some_and(|was| was.mark == now.mark) => Ok(()),
                    (Content::File(held), true) => {
                        let real = real.ok_or_else(|| format!("{} leads to another place now than before. One of them may be yours, so nothing was done.", live.place))?;
                        self.swap(number, row, real, &held.mark, Some(&Held { link: None, ..then.clone() }), steps)
                    }
                    _ => self.swap(number, row, now.fact("at").ok_or(AGAIN)?, &it.own(), Some(then), steps),
                }
            }
            (Content::Registry(now), then) => {
                let mut new: BTreeMap<&String, Option<Value>> = now.keys().map(|name| (name, None)).collect();
                if let Some(Content::Registry(then)) = then {
                    new.extend(then.iter().map(|(name, is)| (name, Some(is.clone()))));
                }
                for (name, put) in new {
                    let was = registry::read(&self.at.here, &live.id.at)?.remove(name);
                    if was.as_ref() != now.get(name) || !matches!(row.read, Way::Registry { off: None, .. }) {
                        return Err(AGAIN.into());
                    }
                    self.write_down(number, steps, Step::Registry { key: live.id.at.clone(), name: name.clone(), was, put: put.clone() })?;
                    registry::write(&self.at.here, &live.id.at, name, put.as_ref())?;
                }
                Ok(())
            }
            _ => Err("We don't know how to take this away.".into()),
        }
    }

    /// The very place that was written down. It can lead into a closed place by now, or elsewhere, and then nobody goes there.
    fn there(&self, at: &str, make: bool) -> Result<Spot, String> {
        let path = text_path(at);
        let spot = self.at.ways.walk(&path, false, make).map_err(|why| format!("{}: {}.", shown(&path), why.say()))?;
        if spot.at() != path {
            return Err(format!("{} leads to {} now. One of them may be yours, so we leave both alone.", shown(&path), shown(&spot.at())));
        }
        Ok(spot)
    }

    fn is(&self, spot: &Spot, mark: &str) -> bool {
        self.at.ways.own(spot).as_deref() == Some(mark)
    }

    /// Puts what was held, or nothing, in the place of what is there, and keeps that.
    fn swap(&self, number: u64, row: &Row, at: &str, out: &str, by: Option<&Held>, steps: &mut Vec<Step>) -> Result<(), String> {
        let (spot, kept, name) = (self.there(at, false)?, self.kept.name(format!("{number}.{}", steps.len())), random().map_err(|e| e.to_string())?);
        let (old, new) = hidden(&spot, &name);
        // `put` is what we put there, never what is found there afterwards: that can be somebody else's already.
        self.write_down(number, steps, Step::File { row: row.id.clone(), at: at.into(), out: out.into(), put: by.map(Held::own), name })?;
        let made = by.map_or(Ok(()), |by| new.make(by)).map_err(about(&spot.at()));
        let done = made.and_then(|()| self.exchange(&spot, out, &old, by.map(|_| &new)));
        if done.is_err() && self.at.ways.own(&old).is_none() {
            // Nothing left its place, so there is nothing to undo.
            let _ = self.at.ways.delete(&new);
            steps.pop();
            self.save_steps(number, false, steps)?;
        }
        done?;
        self.keep(&old, &kept);
        Ok(())
    }

    /// What is at `at` becomes `old`, and only then `new` takes its place, so that neither is ever lost. For a moment there is
    /// nothing. If it is no longer `out`, it goes back.
    fn exchange(&self, at: &Spot, out: &str, old: &Spot, new: Option<&Spot>) -> Result<(), String> {
        if !self.is(at, out) {
            return Err(AGAIN.into());
        }
        let path = at.at();
        at.put(old).map_err(about(&path))?;
        // Somebody can still have been faster. Then what came out is not what was shown.
        let done = if self.is(old, out) { new.map_or(Ok(()), |new| new.put(at)).map_err(about(&path)) } else { Err(AGAIN.into()) };
        if done.is_err() {
            old.put(at).map_err(about(&path))?;
        }
        done
    }

    /// Moves something to where it is kept, or back from there. To another disk only a small file or a link is copied. All else
    /// can be a pipe, or as big as the disk, and stays where it is.
    fn keep(&self, from: &Spot, to: &Spot) {
        if from.put(to).is_ok() {
            return;
        }
        if let Some(held) = self.at.ways.itself(from) {
            let same = to.make(&held).is_ok() && self.is(to, &held.own());
            let _ = self.at.ways.delete(if same { from } else { to });
        }
    }

    /// Ends something new that ran, when the system knows no other of that name. By now its file is gone, so nothing in it is
    /// run at the end. False: it may go on.
    fn stop(&self, row: &Row, live: &Entry, new: bool) -> bool {
        let (Some(stop), true, Some(_), None) = (self.at.rows.stop.as_ref().filter(|_| row.stops), new, live.fact("top"), live.fact("of")) else { return false };
        let says = |lines: &[String], all: bool| {
            let said = self.ask(&stop.ask, &live.facts).ok().flatten().unwrap_or_default();
            let has = |line: &String| String::from_utf8_lossy(&said).lines().any(|one| one == line);
            if all { lines.iter().all(has) } else { lines.iter().any(has) }
        };
        if says(&stop.when, true) && !says(&stop.over, false) {
            let _ = self.ask(&stop.run, &live.facts);
        }
        says(&stop.when, true) && wait_until(|| says(&stop.over, false))
    }

    /// The change is made either way, and at the next start the system reads it by itself.
    fn after<'a>(&self, rows: impl Iterator<Item = &'a str>) {
        for row in rows.collect::<BTreeSet<_>>().into_iter().filter_map(|id| self.row(id).ok()).filter(|row| !row.after.is_empty()) {
            let _ = self.ask(&row.after, &Facts::new());
        }
    }

    /// Looks again whether it is really gone, or really what it was. What could not be moved to the kept folder is not gone where
    /// every name counts.
    fn check(&self, rows: &BTreeSet<String>, todo: &Todo, steps: &[Step]) -> Result<(), String> {
        let aside = |one: &Entry| steps.iter().any(|step| matches!(step, Step::File { name, .. } if one.id.at.contains(name)));
        let fine = || {
            let now = self.look_at(Some(rows));
            let here = now.index();
            now.rows.values().all(|(_, why)| why.is_none()) && !now.entries.iter().any(aside) && todo.iter().all(|(_, live, was)| here.get(&live.id).map(|one| &one.mark) == was.as_ref().map(|was| &was.mark))
        };
        // A file is there or not. A program of the system can need a moment.
        let slow = todo.iter().any(|(row, ..)| row.take.is_some());
        if fine() || (slow && wait_until(fine)) { Ok(()) } else { Err("It was taken away, but something is there again.".into()) }
    }

    fn undo(&self, number: u64) -> Result<Removed, String> {
        self.back(number, &mut self.known(number)?).map(|()| Removed { undo: number, says: Vec::new() })
    }

    fn known(&self, number: u64) -> Result<Vec<Step>, String> {
        if self.at.ways.own(&self.json(number)).is_none() {
            return Err(format!("Nothing is kept with number {number}."));
        }
        self.book(number).map(|(_, steps)| steps).ok_or_else(|| "Somebody changed what was written down about this, so nothing was done.".into())
    }

    fn forget(&self, number: u64) -> Result<Removed, String> {
        for step in self.book(number).map(|(_, steps)| steps).unwrap_or_default() {
            // What could not be moved to the kept folder is next to where it was.
            let Step::File { at, out, name, .. } = step else { continue };
            if let Some(old) = self.there(&at, false).ok().map(|at| hidden(&at, &name).0).filter(|old| self.is(old, &out)) {
                self.at.ways.delete(&old).map_err(about(&old.at()))?;
            }
        }
        self.clear(number)?;
        self.over(number).map(|()| Removed { undo: number, says: Vec::new() })
    }

    /// Only what has the name of a step.
    fn clear(&self, number: u64) -> Result<(), String> {
        for (_, step) in self.names()?.into_iter().filter(|(of, what)| *of == number && what.parse::<usize>().is_ok()) {
            let one = self.kept.name(format!("{number}.{step}"));
            self.at.ways.delete(&one).map_err(about(&one.at()))?;
        }
        Ok(())
    }

    /// The number stays taken, so that it never comes to mean something else.
    fn over(&self, number: u64) -> Result<(), String> {
        let over = self.kept.name(format!("{number}.over"));
        over.write(b"").and_then(|()| self.at.ways.delete(&self.json(number))).map_err(about(&over.at()))
    }

    /// From the last step to the first. Those that are left after an error stay written down.
    fn back(&self, number: u64, steps: &mut Vec<Step>) -> Result<(), String> {
        let rows: Vec<String> = steps.iter().filter_map(|step| if let Step::File { row, .. } = step { Some(row.clone()) } else { None }).collect();
        while let Some(step) = steps.last().cloned() {
            self.undo_one(&step, &self.kept.name(format!("{number}.{}", steps.len() - 1)))?;
            steps.pop();
            self.save_steps(number, false, steps)?;
        }
        self.after(rows.iter().map(String::as_str));
        // All is back. If something else is left there, that is no reason to say otherwise.
        let _ = self.clear(number);
        self.over(number)
    }

    fn undo_one(&self, step: &Step, kept: &Spot) -> Result<(), String> {
        match step {
            Step::File { at, out, put, name, .. } => {
                let at = self.there(at, true)?;
                let ((old, new), now) = (hidden(&at, name), self.at.ways.own(&at));
                // Otherwise it never went, or is back already.
                if now.as_ref() != Some(out) {
                    if now.is_some() && now != *put {
                        return Err(NEWER.into());
                    }
                    if self.is(kept, out) {
                        // Half of a copy, from before a crash.
                        let _ = self.at.ways.delete(&old);
                        self.keep(kept, &old);
                    }
                    if !self.is(&old, out) {
                        return Err(format!("What was taken from {} is not where we kept it, or somebody changed it. Nothing was done.", shown(&at.at())));
                    }
                    let done = match &now {
                        Some(put) => self.exchange(&at, put, &new, Some(&old)),
                        None => old.put(&at).map_err(about(&at.at())),
                    };
                    if let Err(why) = done {
                        self.keep(&old, kept);
                        return Err(if why == AGAIN { NEWER.into() } else { why });
                    }
                }
                // What we made. It is here after an exchange, and when it never took its place.
                if put.is_some() {
                    let _ = self.at.ways.delete(&new);
                }
                Ok(())
            }
            Step::Registry { key, name, was, put } => match registry::read(&self.at.here, key)?.remove(name) {
                now if now == *was => Ok(()),
                now if now != *put => Err(NEWER.into()),
                _ => registry::write(&self.at.here, key, name, was.as_ref()),
            },
            Step::Run { id, facts, mark, out, left } => {
                let now = self.live(id)?.map(|now| now.mark);
                let one = Entry { id: id.clone(), facts: facts.clone(), mark: mark.clone(), ..Entry::default() };
                match (now.as_ref() == Some(mark), out) {
                    (true, true) => Ok(()),
                    (true, false) => self.tell(self.row(&id.row)?, &one, false),
                    (false, true) if now == *left => self.tell(self.row(&id.row)?, &one, true),
                    (false, false) if now.is_none() => Ok(()),
                    _ => Err(NEWER.into()),
                }
            }
        }
    }

    fn write_down(&self, number: u64, steps: &mut Vec<Step>, step: Step) -> Result<(), String> {
        steps.push(step);
        self.save_steps(number, false, steps)
    }

    fn json(&self, number: u64) -> Spot {
        self.kept.name(format!("{number}.json"))
    }

    /// Whether somebody was told how it ended, and the steps.
    fn book(&self, number: u64) -> Option<(bool, Vec<Step>)> {
        self.unseal(&self.json(number), &format!("undo {number}"))
    }

    fn save_steps(&self, number: u64, told: bool, steps: &[Step]) -> Result<(), String> {
        self.seal(&self.json(number), &format!("undo {number}"), &(told, steps))
    }

    /// What is in the kept folder, as `<number>.<what>`.
    fn names(&self) -> Result<Vec<(u64, String)>, String> {
        let all = self.kept.list().and_then(|all| all.collect::<io::Result<Vec<_>>>()).map_err(about(&self.kept.name("").at()))?;
        Ok(all.iter().filter_map(|(name, _)| name.to_str()?.split_once('.').and_then(|(number, what)| Some((number.parse().ok()?, what.into())))).collect())
    }

    /// One that never was used. Somebody can have put a file with the biggest number there is.
    fn number(&self) -> Result<u64, String> {
        let taken: BTreeSet<u64> = self.names()?.into_iter().map(|(number, _)| number).collect();
        let last = taken.iter().rev().find(|number| **number < 1 << 40).copied().unwrap_or(0);
        (last + 1..).find(|number| !taken.contains(number)).ok_or_else(|| "There are no numbers left.".into())
    }
}

/// Up to two seconds.
fn wait_until(is: impl Fn() -> bool) -> bool {
    (0..10).any(|_| is() || {
        std::thread::sleep(Duration::from_millis(200));
        false
    })
}

/// Here and not in `tests/`, because from there nobody can hit the moment between the last look and the change.
#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::starts::{disk, Here, Seal};
    use std::fs;

    /// Somebody swaps the guest's file with the owner's all the time. Whenever it says that it worked, the guest's came out, and
    /// whenever not, both are where they can be found.
    #[test]
    fn another_file_is_not_taken_out() {
        let place = std::env::temp_dir().canonicalize().unwrap().join(format!("xdive-take-{}", std::process::id()));
        let here = Here { root: "/".into(), facts: Facts::new(), patience: Duration::from_secs(9) };
        let seal = Seal { seal: Box::new(|text| text.into()), open: Box::new(|text| Some(text.into())) };
        let starts = Starts::with(r#"{"rows": [], "cant_see": []}"#, here, place.clone(), seal).ok().unwrap().0;
        let spot = |name: &str| starts.kept.name(name);
        let (path, other) = (place.join("a"), place.join("b"));
        let (mut worked, mut not) = (0, 0);
        for round in 0..200 {
            let new = (round % 2 == 0).then(|| spot("new"));
            [("a", "guest"), ("b", "owner"), ("new", "before")].iter().for_each(|(name, text)| fs::write(place.join(name), text).unwrap());
            let (shown, stop) = (starts.at.ways.own(&spot("a")).unwrap(), AtomicBool::new(false));
            let done = std::thread::scope(|threads| {
                threads.spawn(|| while !stop.load(SeqCst) {
                    let _ = disk::swap(&path, &other);
                });
                let done = starts.exchange(&spot("a"), &shown, &spot("old"), new.as_ref());
                stop.store(true, SeqCst);
                done
            });
            let mut left: Vec<_> = ["a", "b", "old"].iter().filter_map(|name| fs::read_to_string(place.join(name)).ok()).collect();
            left.sort();
            if done.is_ok() {
                worked += 1;
                assert_eq!(fs::read_to_string(place.join("old")).unwrap(), "guest");
            } else {
                not += 1;
                assert_eq!(left, ["guest", "owner"], "{done:?}");
            }
            let _ = fs::remove_file(place.join("old"));
        }
        assert!(worked > 0 && not > 0, "{worked} {not}");
        // And somebody writes a new one as soon as there is none. Whenever they could, theirs is what is there.
        let mut not = 0;
        for _ in 0..200 {
            [("a", "guest"), ("new", "before")].iter().for_each(|(name, text)| fs::write(place.join(name), text).unwrap());
            let (shown, stop) = (starts.at.ways.own(&spot("a")).unwrap(), AtomicBool::new(false));
            let (done, theirs) = std::thread::scope(|threads| {
                let writer = threads.spawn(|| {
                    while !stop.load(SeqCst) {
                        if fs::File::create_new(&path).is_ok() {
                            return true;
                        }
                    }
                    false
                });
                let done = starts.exchange(&spot("a"), &shown, &spot("old"), Some(&spot("new")));
                stop.store(true, SeqCst);
                (done, writer.join().unwrap())
            });
            not += u32::from(theirs);
            let is = ["a", "old"].map(|name| fs::read_to_string(place.join(name)).ok());
            let is = is.each_ref().map(Option::as_deref);
            match (&done, theirs) {
                (Ok(()), false) => assert_eq!(is, [Some("before"), Some("guest")]),
                (Err(_), true) => assert_eq!(is, [Some(""), Some("guest")]),
                // A Mac says already that something is there when theirs is only about to be made. Then all is as it was.
                (Err(_), false) => assert_eq!(is, [Some("guest"), None]),
                (Ok(()), true) => panic!("theirs is gone: {is:?}"),
            }
            ["old", "new"].iter().for_each(|name| drop(fs::remove_file(place.join(name))));
        }
        assert!(not > 0);
        fs::remove_dir_all(place).unwrap();
    }
}
