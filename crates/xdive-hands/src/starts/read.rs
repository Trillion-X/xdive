//! The few ways of reading. Nothing that is found is run, and what can't be read is named as such.

use super::registry;
use super::rows::{fits, Facts, Form, Row, Said, Way};
use super::way::{mark, path_text, Stop, DEEP, HIDDEN};
use super::{At, Content, Entry, Id};
use base64::{engine::general_purpose::STANDARD_NO_PAD, Engine};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Instant;

/// The most a whole look keeps. After that only marks are kept, and in the end nothing more is looked at. All of it is said.
pub(super) const ALL: usize = 32 << 20;
/// How many letters of a name, and of what it runs, are shown. The rest is counted.
const NAME: usize = 120;
const RUNS: usize = 600;

/// Words from somebody else, made safe to show: on one line, nothing invisible, and not endless.
pub(super) fn clean(text: &str, most: usize) -> String {
    let (mut shown, mut count, mut gap) = (String::new(), 0, false);
    for letter in text.chars() {
        if letter.is_whitespace() {
            gap = count > 0;
            continue;
        }
        count += 1 + usize::from(gap);
        if count <= most {
            shown += if gap { " " } else { "" };
            if hidden(letter) {
                shown.extend(letter.escape_unicode());
            } else {
                shown.push(letter);
            }
        }
        gap = false;
    }
    if count > most {
        shown += &format!(" … and {} more letters", count - most);
    }
    shown
}

pub(super) fn shown(path: &Path) -> String {
    clean(&path.to_string_lossy(), RUNS)
}

/// Letters that can't be seen, or that turn others around.
fn hidden(letter: char) -> bool {
    letter.is_control()
        || matches!(letter, '\u{ad}' | '\u{34f}' | '\u{61c}' | '\u{115f}' | '\u{1160}' | '\u{17b4}' | '\u{17b5}' | '\u{180b}'..='\u{180e}'
            | '\u{200b}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{2800}' | '\u{3164}' | '\u{feff}' | '\u{ffa0}'
            | '\u{fff9}'..='\u{fffb}' | '\u{e0000}'..='\u{e0fff}')
}

/// Files from Windows are often in its own two-byte letters.
pub(super) fn text(bytes: &[u8]) -> String {
    let wide = |of: fn([u8; 2]) -> u16| String::from_utf16_lossy(&bytes[2..].chunks_exact(2).map(|two| of([two[0], two[1]])).collect::<Vec<_>>());
    match bytes {
        [0xff, 0xfe, ..] => wide(u16::from_le_bytes),
        [0xfe, 0xff, ..] => wide(u16::from_be_bytes),
        _ => String::from_utf8_lossy(bytes).trim_start_matches('\u{feff}').into(),
    }
}

/// One line, made safe to show. A key for SSH is shown by its own fingerprint, because the name behind it can say anything.
pub(super) fn line(line: &str, most: usize) -> String {
    let (mut quoted, mut last) = (false, ' ');
    // Spaces between quotes belong to an option such as command="...".
    let parts: Vec<&str> = line.trim().split(|letter: char| {
        quoted ^= letter == '"' && last != '\\';
        last = letter;
        letter.is_whitespace() && !quoted
    }).filter(|part| !part.is_empty()).collect();
    let kind = parts.iter().position(|part| ["ssh-", "ecdsa-", "sk-"].iter().any(|kind| part.starts_with(kind)));
    let key = kind.and_then(|at| Some((at, STANDARD_NO_PAD.decode(parts.get(at + 1)?.trim_end_matches('=')).ok()?)));
    let Some((at, key)) = key else { return clean(line, most) };
    let print = STANDARD_NO_PAD.encode(ring::digest::digest(&ring::digest::SHA256, &key));
    clean(&format!("{} Key SHA256:{print} {}", parts[..at].join(" "), parts[at + 2..].join(" ")), most)
}

/// The lines that do something, up to three, and how many more there are.
fn some_lines<'a>(lines: impl IntoIterator<Item = &'a str>) -> String {
    let lines: Vec<_> = lines.into_iter().map(str::trim).filter(|line| !line.is_empty() && !line.starts_with('#')).collect();
    let shown: Vec<_> = lines.iter().take(3).map(|one| line(one, RUNS / 3)).collect();
    let more = lines.len() - shown.len();
    shown.join(" ⏎ ") + &if more > 0 { format!(" ⏎ and {more} more lines") } else { String::new() }
}

/// What is read off one file's words.
#[derive(Default)]
struct Meaning {
    name: Option<String>,
    runs: String,
    label: Option<String>,
    /// Its first two words, if it is a command. For a job all of them.
    words: Vec<String>,
    /// The values a job gets, as `NAME => value`.
    with: Option<String>,
}

fn meaning(form: &Form, words: &[u8]) -> Result<Meaning, String> {
    let text = text(words);
    Ok(match form {
        Form::Text if words.contains(&0) && !words.starts_with(&[0xff, 0xfe]) && !words.starts_with(&[0xfe, 0xff]) => Meaning { runs: format!("Not text, {} bytes", words.len()), ..Meaning::default() },
        Form::Text => Meaning { runs: some_lines(text.lines()), ..Meaning::default() },
        Form::Launchd => launchd(words)?,
        Form::Keys(keys) => {
            // A line that ends in a backslash goes on in the next.
            let text = text.replace("\\\r\n", " ").replace("\\\n", " ");
            let pairs = || text.lines().filter_map(|line| line.split_once('=')).map(|(key, is)| (key.trim(), is.trim()));
            let runs = || pairs().filter(|(key, is)| !is.is_empty() && keys.iter().any(|one| one == key));
            let shown: Vec<_> = runs().map(|(key, is)| if key.starts_with("Exec") { is.into() } else { format!("{key}={is}") }).collect();
            // systemd has signs of its own before the program.
            let first = runs().find(|(key, _)| key.starts_with("Exec")).map_or("", |(_, is)| is.trim_start_matches(['-', '@', ':', '+', '!', '|']));
            let words = first.split_whitespace().take(2).map(|word| word.trim_matches('"').into()).collect();
            let name = pairs().find(|(key, _)| *key == "Name").map(|(_, is)| is.into());
            Meaning { name, runs: some_lines(shown.iter().map(String::as_str)), words, ..Meaning::default() }
        }
    })
}

/// A small file can stand for endlessly many things, or for boxes in boxes that no program survives taking apart.
fn plist(words: &[u8]) -> Result<plist::Dictionary, String> {
    // Our reader leaves these words out without a sign, and macOS does not.
    if memchr::memmem::find(words, b"<![CDATA[").is_some() {
        return Err("it is a property list written so that programs read it differently".into());
    }
    let (mut deep, mut size, mut events) = (0usize, 0, Vec::new());
    for event in plist::stream::Reader::new(std::io::Cursor::new(words)) {
        let event = event.map_err(|e| format!("it is a broken property list: {e}"))?;
        match event {
            plist::stream::Event::StartArray(_) | plist::stream::Event::StartDictionary(_) => deep += 1,
            plist::stream::Event::EndCollection => deep = deep.saturating_sub(1),
            // One text can be named very often, and each time it is there once more.
            plist::stream::Event::String(ref text) => size += text.len(),
            plist::stream::Event::Data(ref data) => size += data.len(),
            _ => {}
        }
        events.push(Ok(event));
        if deep > 64 || events.len() > 100_000 || size > 4 << 20 {
            return Err("it is a property list made to be too much".into());
        }
    }
    let value = plist::Value::from_events(events).map_err(|e| format!("it is a broken property list: {e}"))?;
    value.into_dictionary().ok_or_else(|| "it is a property list of another kind".into())
}

fn launchd(words: &[u8]) -> Result<Meaning, String> {
    let all = plist(words)?;
    let text = |name: &str| all.get(name).and_then(plist::Value::as_string).map(str::to_owned);
    let mut line: Vec<_> = all.get("ProgramArguments").and_then(plist::Value::as_array).into_iter().flatten().filter_map(|one| one.as_string()).map(str::to_owned).collect();
    // This one is really run. The first argument is then only what it is told its name is.
    if let Some(program) = text("Program") {
        line.splice(..line.len().min(1), [program]);
    }
    let with = all.get("EnvironmentVariables").and_then(plist::Value::as_dictionary).into_iter().flatten();
    let with: Vec<_> = with.map(|(name, is)| format!("{name} => {}", is.as_string().unwrap_or("?").replace('\n', "\\n"))).collect();
    let with = with.join("\n");
    // Counts only for a job that an app brings along in another way. So it stands next to the others, and in no one's place.
    let bundle = text("BundleProgram").map_or_else(String::new, |program| format!(" (BundleProgram {})", clean(&program, RUNS)));
    let label = text("Label");
    Ok(Meaning { name: label.clone(), label, runs: clean(&line.join(" "), RUNS) + &bundle + &names(&with), words: line, with: Some(with) })
}

/// The name in `NAME => value`.
pub(super) fn name_of(line: &str) -> &str {
    line.split(" => ").next().unwrap_or(line)
}

/// What a job gets can be a secret of the owner's, so only the names are shown.
fn names(with: &str) -> String {
    let names: Vec<_> = with.lines().map(name_of).collect();
    if names.is_empty() { String::new() } else { format!(" (with {})", clean(&names.join(", "), RUNS)) }
}

/// One star at most.
fn named(name: &str, form: &str) -> bool {
    match form.split_once('*') {
        Some((from, to)) => name.len() >= from.len() + to.len() && name.starts_with(from) && name.ends_with(to),
        None => name == form,
    }
}

/// The key of an entry that stands for a whole folder which can't be read.
pub(super) const FOLDER: &str = "folder";

pub(super) struct Reader {
    at: Arc<At>,
    /// What one row may take.
    pub until: Instant,
    /// How much may still be kept.
    pub room: usize,
    pub found: Vec<Entry>,
    /// Every folder that was looked at, and where it really is.
    pub leads: BTreeMap<String, String>,
    /// What the look has to say of this row.
    pub says: Vec<String>,
    /// What programs said. Several rows ask the same.
    said: BTreeMap<Vec<String>, Vec<u8>>,
}

impl Reader {
    pub fn new(at: Arc<At>, room: usize) -> Self {
        Self { at, until: Instant::now(), room, found: Vec::new(), leads: BTreeMap::new(), says: Vec::new(), said: BTreeMap::new() }
    }

    /// Everything one row leads to. After an error it counts as not read, and what was found of it is dropped.
    pub fn row(&mut self, n: usize) -> Result<(), String> {
        let at = Arc::clone(&self.at);
        let row = &at.rows.rows[n];
        let room = self.room;
        let read = match &row.read {
            Way::Files { folders, only, deep, form, brings } => self.files(row, folders, only, *deep, form, brings.as_deref()),
            Way::Said(said) => self.said(row, said),
            Way::Registry { keys, only, off } => self.registry(row, keys, only, off.as_ref()),
        };
        if read.is_err() {
            self.found.clear();
            self.room = room;
        }
        read
    }

    fn add(&mut self, row: &Row, mut entry: Entry) -> Result<(), String> {
        let size = |one: &Entry| {
            let held = match &one.content {
                Content::File(held) => held.bytes.as_ref().map_or(0, Vec::len) + held.rights.as_ref().map_or(0, Vec::len),
                Content::Registry(values) => values.values().map(|(_, is)| is.len()).sum(),
                Content::Said => 0,
            };
            // What an entry takes besides its words.
            1_000 + held + one.runs.len() + one.place.len() * 3 + one.facts.values().map(String::len).sum::<usize>()
        };
        if let (true, Content::File(held)) = (size(&entry) > self.room, &mut entry.content) {
            held.bytes = None;
            entry.unreadable = Some("there is too much here to keep a copy of it".into());
        }
        self.on_time(&entry.place)?;
        self.room = self.room.checked_sub(size(&entry)).ok_or("there is too much here to look at")?;
        entry.by_hand = row.by_hand.clone().or(entry.by_hand);
        (entry.kind, entry.id.row) = (row.kind.clone(), row.id.clone());
        self.found.push(entry);
        Ok(())
    }

    fn on_time(&self, place: &str) -> Result<(), String> {
        if Instant::now() > self.until { Err(format!("there was no time left to look at all of {place}")) } else { Ok(()) }
    }

    /// A change of what is behind this is not seen, so the owner has to hear of it.
    fn unseen(&mut self, path: &str, why: &str) {
        self.says.push(format!("{path} {}. A change there isn't seen.", why.trim_start_matches("it ").trim_end_matches(", not read")));
    }

    /// What a program looks like, so that another one in its place shows. The second word counts if it is a full path, as in
    /// `/bin/sh /somewhere/script`.
    fn program(&mut self, words: &[String]) -> Option<String> {
        let mut all = Vec::new();
        for word in words.iter().take(2).filter(|word| Path::new(word).is_absolute()) {
            match self.at.ways.looks(Path::new(word)) {
                Ok(looks) => all.extend(looks.map(|looks| format!("{word} {looks}"))),
                Err(Stop::Nothing(_)) => {}
                Err(Stop::Why(why)) => self.unseen(&clean(word, RUNS), &why),
            }
        }
        (!all.is_empty()).then(|| all.join("\n"))
    }

    fn files(&mut self, row: &Row, folders: &[String], only: &[String], deep: bool, form: &Form, brings: Option<&str>) -> Result<(), String> {
        let only = only.iter().map(|name| self.at.here.fill(name, &Facts::new())).collect::<Result<Vec<_>, _>>()?;
        let listed = only.iter().any(|name| name.contains('*'));
        // Two ways to one place are one thing.
        let mut seen = BTreeSet::new();
        for folder in folders {
            let mut todo = vec![(self.at.here.path(folder)?, 0)];
            while let Some((folder, down)) = todo.pop() {
                self.on_time(&shown(&folder))?;
                let mut paths = Vec::new();
                if listed {
                    match self.names(&folder, deep.then_some(down), &only, &mut todo) {
                        Ok(names) => paths = names,
                        Err(Stop::Nothing(_)) => {}
                        // One folder that can't be read is one entry, and the rest is looked at.
                        Err(Stop::Why(why)) => self.folder(row, &folder, &why)?,
                    }
                } else {
                    paths.extend(only.iter().map(|name| folder.join(name)));
                }
                for path in paths {
                    self.on_time(&shown(&folder))?;
                    self.file(row, &path, form, down == 0, brings, &mut seen)?;
                }
            }
        }
        Ok(())
    }

    /// The paths in a folder that are to be read, and more folders to do.
    fn names(&mut self, folder: &Path, deep: Option<usize>, only: &[String], todo: &mut Vec<(PathBuf, usize)>) -> Result<Vec<PathBuf>, Stop> {
        self.lead(folder);
        let mut paths = Vec::new();
        for (name, kind) in self.at.ways.names(folder)? {
            let is = only.iter().any(|form| named(&name.to_string_lossy(), form));
            match deep {
                // What we took out and could not keep elsewhere. Nothing starts it under that name.
                Some(_) if !is && name.to_string_lossy().starts_with(HIDDEN) => {}
                Some(down) if down < DEEP && kind.is_dir() => todo.push((folder.join(name), down + 1)),
                // A folder behind a link is not gone into. It is named, like everything that can't be read.
                _ if is || (deep.is_some() && !kind.is_file()) => paths.push(folder.join(name)),
                _ => {}
            }
        }
        Ok(paths)
    }

    /// Notes where a folder really is, also when it is not there: a link that comes later can make it another one.
    fn lead(&mut self, folder: &Path) {
        let folder_text = path_text(folder);
        if !self.leads.contains_key(&folder_text) {
            self.leads.extend(self.at.ways.real(folder).map(|real| (folder_text, path_text(&real))));
        }
    }

    fn folder(&mut self, row: &Row, path: &Path, why: &str) -> Result<(), String> {
        self.unseen(&shown(path), why);
        self.add(row, Entry {
            name: clean(&path.file_name().unwrap_or_default().to_string_lossy(), NAME),
            place: shown(path),
            by_hand: Some("We can't look into this folder, and it may hold things of yours too. Look into it yourself.".into()),
            id: Id { at: path_text(path), key: FOLDER.into(), ..Id::default() },
            mark: mark([why.as_bytes()]),
            unreadable: Some(why.into()),
            ..Entry::default()
        })
    }

    /// `top`: it lies in the folder the row names, not in one inside that.
    fn file(&mut self, row: &Row, path: &Path, form: &Form, top: bool, brings: Option<&str>, seen: &mut BTreeSet<PathBuf>) -> Result<(), String> {
        self.lead(path.parent().unwrap_or(path));
        let Some((held, at, real)) = self.at.ways.held(path) else { return Ok(()) };
        let place = shown(path);
        if at.as_ref().is_some_and(|at| !seen.insert(at.clone())) {
            return Ok(());
        }
        if let (Some(why), None) = (&held.why, &real) {
            self.unseen(&place, why);
        }
        let (meaning, broken) = match held.bytes.as_deref().map_or_else(|| Ok(Meaning::default()), |words| meaning(form, words)) {
            Ok(meaning) => (meaning, None),
            Err(why) => (Meaning::default(), Some(why)),
        };
        if let (Some(word), Some(words)) = (brings, held.bytes.as_deref()) {
            let first = |line: &str| line.trim_start().split(|letter: char| letter.is_whitespace() || letter == '=').next().is_some_and(|first| first.trim_matches('"').eq_ignore_ascii_case(word));
            self.says.extend(text(words).lines().filter(|line| first(line)).take(20).map(|line| format!("{place} brings in other files, not read: {}", clean(line, NAME))));
        }
        let file = path.file_name().unwrap_or_default();
        let by_hand = at.is_none().then(|| format!("We don't go there: {}.", held.why.as_deref().unwrap_or_default()));
        let real = real.map(|real| path_text(&real));
        let facts = [
            ("path", path.to_str().map(Into::into)),
            ("file", file.to_str().map(Into::into)),
            ("label", meaning.label),
            ("line", Some(meaning.words.join("\n")).filter(|line| !line.is_empty())),
            ("with", meaning.with),
            ("looks", self.program(&meaning.words)),
            ("top", top.then(String::new)),
            ("at", at.map(|at| path_text(&at))),
            ("of", real.clone().filter(|_| held.link.is_some())),
            ("real", real),
        ];
        let facts = facts.into_iter().filter_map(|(what, is)| Some((what.into(), is?))).collect();
        let name = meaning.name.map(|name| clean(&name, NAME)).filter(|name| !name.is_empty());
        self.add(row, Entry {
            name: name.unwrap_or_else(|| clean(&file.to_string_lossy(), NAME)),
            runs: meaning.runs,
            place,
            unreadable: held.why.as_ref().map(|why| clean(why, RUNS)).or(broken),
            by_hand,
            id: Id { at: path_text(path), ..Id::default() },
            mark: mark([held.link.as_deref().unwrap_or("\0").as_bytes(), held.mark.as_bytes()]),
            content: Content::File(held),
            facts,
            ..Entry::default()
        })
    }

    fn ask(&mut self, form: &[String], of: &Facts) -> Result<Option<Vec<u8>>, String> {
        let words = self.at.here.command(form, of)?;
        if !self.said.contains_key(&words) {
            let Some(said) = self.at.here.run(&words, self.until)? else { return Ok(None) };
            self.said.insert(words.clone(), said);
        }
        Ok(self.said.get(&words).cloned())
    }

    fn said(&mut self, row: &Row, said: &Said) -> Result<(), String> {
        let all = match self.ask(&said.ask, &Facts::new()) {
            Err(why) if !said.none.is_empty() && why.contains(&said.none) => return Ok(()),
            all => all?,
        };
        let Some(all) = all else { return Ok(()) };
        let all = text(&all);
        if said.whole {
            let facts = [("name", row.kind.as_str()), ("text", all.strip_suffix('\n').unwrap_or(&all)), ("whole", "")];
            let facts = facts.into_iter().map(|(what, is)| (what.into(), is.into())).collect();
            return if all.trim().is_empty() { Ok(()) } else { self.one_said(row, said, &row.kind, Some(facts), &[], None) };
        }
        let mut lines = all.lines();
        if let Some(part) = &said.part {
            lines.by_ref().find(|line| line == part);
        }
        // With what comes before the first fact in it.
        let each: Vec<_> = said.each.iter().map(|form| self.at.here.known(form)).map(|form| (form.split('{').next().unwrap_or_default().to_owned(), form)).collect();
        let mut blocks: Vec<(String, Option<Facts>, Vec<&str>)> = Vec::new();
        let mut open = false;
        for line in lines {
            // Inside an entry only a line without spaces before it begins another one: the rest is up to the program.
            let first = !open || said.end.is_none() || !line.starts_with(char::is_whitespace);
            let fit = each.iter().filter(|_| first).find_map(|(begins, form)| Some((begins, fits(form, line.trim())?)));
            if let Some((begins, mut facts)) = fit {
                facts.insert("in".into(), begins.trim_end_matches('/').into());
                let key = begins.to_owned() + facts.get("name").map_or(line, String::as_str);
                blocks.push((key, Some(facts), vec![line]));
            // A name with a line break in it. It is there, and more is not known.
            } else if first && each.iter().any(|(begins, _)| !begins.is_empty() && line.starts_with(begins)) {
                blocks.push((line.into(), None, vec![line]));
            } else if open {
                blocks.last_mut().expect("one is open").2.push(line);
            } else {
                continue;
            }
            open = said.end.as_deref() != Some(line);
        }
        blocks.retain(|(_, facts, lines)| facts.is_none() || listed(said, lines));
        let mut count = BTreeMap::new();
        blocks.iter().for_each(|(key, ..)| *count.entry(key.clone()).or_insert(0) += 1);
        for (key, facts, lines) in blocks {
            // The system has each name once. Then somebody wrote a line break and a second one into a value of their own.
            match count.insert(key.clone(), 0) {
                Some(0) => {}
                Some(1) => self.one_said(row, said, &key, facts, &lines, None)?,
                _ => self.one_said(row, said, &key, facts, &lines, Some("it is in the list twice"))?,
            }
        }
        Ok(())
    }

    fn one_said(&mut self, row: &Row, said: &Said, key: &str, facts: Option<Facts>, lines: &[&str], twice: Option<&str>) -> Result<(), String> {
        let mut unreadable = facts.is_none().then_some("its name can't be read").or(twice).map(str::to_owned);
        let mut facts = facts.unwrap_or_default();
        let name = facts.get("name").map_or(key, String::as_str).to_owned();
        for (name, is) in said.more.iter().filter_map(|form| head(lines).find_map(|line| fits(form, line))).flatten() {
            facts.entry(name).or_insert(is);
        }
        facts.remove("_");
        let list = |from: &String| lines.iter().skip_while(|line| line.strip_prefix('\t') != Some(from)).skip(1).take_while(|line| **line != "\t}").map(|line| line.trim_start()).collect::<Vec<_>>();
        let mut words = Vec::new();
        if let Some(list) = said.list.as_ref().map(list) {
            words.extend(facts.get("program").map(String::as_str).or(list.first().copied()).into_iter().chain(list.iter().skip(1).copied()).map(str::to_owned));
            facts.insert("list".into(), list.join("\n"));
            facts.insert("line".into(), words.join("\n"));
        }
        if let Some(with) = &said.with {
            // A value can have a line like the first of this list in it, but it can't take the real one away. So all of them count.
            let all: Vec<_> = lines.iter().skip_while(|line| line.strip_prefix('\t') != Some(with)).filter_map(|line| line.strip_prefix("\t\t")).filter(|line| line.contains(" => ")).collect();
            facts.insert("with".into(), all.join("\n"));
        }
        if !said.text.is_empty() && unreadable.is_none() {
            match self.ask(&said.text, &facts).map(|text| text.map(String::from_utf8)) {
                Ok(Some(Ok(text))) if !text.trim().is_empty() => drop(facts.insert("text".into(), text.strip_suffix('\n').unwrap_or(&text).into())),
                Ok(Some(Err(text))) => unreadable = Some(format!("it is not text: {}", clean(&String::from_utf8_lossy(text.as_bytes()), NAME))),
                Err(why) => unreadable = Some(clean(&why, NAME)),
                // It has ended meanwhile, or never was one.
                _ => return Ok(()),
            }
        } else if said.text_follows {
            facts.insert("text".into(), lines[1..].join("\n"));
        }
        if said.quoted {
            facts.entry("text".into()).and_modify(|text| *text = unquoted(text));
        }
        let every = if said.every.is_empty() { Vec::new() } else { extract_every(lines, &said.every) };
        let runs = match facts.get("text").filter(|_| said.runs.is_empty()) {
            _ if unreadable.is_some() => String::new(),
            _ if !said.every.is_empty() => some_lines(every.iter().map(String::as_str)),
            Some(text) if said.whole => some_lines(text.lines()),
            // What comes before is what `at` puts there itself.
            Some(text) => some_lines(text.lines().filter(|line| !line.trim().is_empty()).rev().take(3).collect::<Vec<_>>().into_iter().rev()),
            None => clean(&self.at.here.fill(&said.runs, &facts)?, RUNS) + &names(facts.get("with").map_or("", String::as_str)),
        };
        let mark = mark(facts.iter().flat_map(|(name, is)| [name.as_bytes(), is.as_bytes()]).chain(unreadable.as_ref().map(String::as_bytes)));
        let lost = said.lost && (!key.is_ascii() || key.contains('?'));
        let unsure = said.unsure.as_ref().filter(|(forms, _)| lost || lines.iter().any(|line| forms.iter().any(|form| fits(form, line.trim()).is_some())));
        let by_hand = match (twice, &unreadable) {
            (Some(_), _) => Some("There can be only one of this name, so one of them is made up, and it may be the other that is yours. We leave both alone. Take away what else is new first, and look again.".into()),
            (_, Some(_)) => Some("It can't be read whole, so we couldn't bring it back, and leave it alone.".into()),
            _ => unsure.map(|(_, words)| words.clone()),
        };
        let leads = facts.get("path").and_then(|path| self.at.ways.real(Path::new(path))).map(|real| path_text(&real));
        for (what, is) in [("of", said.of.as_ref().and_then(|of| self.at.here.fill(of, &facts).ok())), ("off", said.off.clone()), ("looks", self.program(&words)), ("leads", leads)] {
            facts.extend(is.map(|is| (what.into(), is)));
        }
        let place = facts.get("path").map_or_else(|| self.at.here.known(&said.ask.join(" ")), |path| clean(path, RUNS));
        let id = Id { key: key.into(), ..Id::default() };
        self.add(row, Entry { name: clean(&name, NAME), runs, place, unreadable, by_hand, id, mark, facts, ..Entry::default() })
    }

    fn registry(&mut self, row: &Row, keys: &[String], only: &[String], off: Option<&(String, u32)>) -> Result<(), String> {
        let mut found = Vec::new();
        let mut denied = Vec::new();
        for key in keys {
            let subkeys = if off.is_some() {
                match registry::inside_any(&self.at.here, key)? {
                    registry::Subkeys::Names(names) => names,
                    registry::Subkeys::Denied(why) => {
                        denied.push((key.clone(), why));
                        Vec::new()
                    }
                }
            } else {
                Vec::new()
            };
            for name in subkeys {
                let key = format!("{key}\\{name}");
                let mut values = registry::Values::new();
                let mut key_denied = false;
                for name in only {
                    let (folder, value) = registry::spot(&key, name);
                    match registry::read_any(&self.at.here, &folder)? {
                        registry::KeyRead::Values(mut got) => {
                            values.extend(got.remove(value).map(|is| (name.clone(), is)));
                        }
                        registry::KeyRead::Denied(why) => {
                            denied.push((folder.clone(), why));
                            if folder == key {
                                key_denied = true;
                                break;
                            }
                        }
                    }
                }
                if key_denied {
                    continue;
                }
                let switch = off.and_then(|(switch, off)| Some((switch, values.get(switch).filter(|(_, is)| is != &off.to_le_bytes())?)));
                let Some((switch, _)) = switch else { continue };
                let runs: Vec<_> = values.iter().filter(|(name, _)| *name != switch).map(|(_, is)| registry::words(is)).collect();
                found.push((name, runs.join(" "), key, String::new(), values));
            }
            if off.is_none() {
                match registry::read_any(&self.at.here, key)? {
                    registry::KeyRead::Values(values) => {
                        for (name, is) in values {
                            if only.is_empty() || only.iter().any(|one| one.eq_ignore_ascii_case(&name)) {
                                found.push((name.clone(), registry::words(&is), key.clone(), name.clone(), [(name, is)].into()));
                            }
                        }
                    }
                    registry::KeyRead::Denied(why) => denied.push((key.clone(), why)),
                }
            }
        }
        for (folder, why) in denied {
            self.unseen(&clean(&folder, RUNS), &why);
        }
        for (name, runs, at, key, values) in found {
            self.add(row, Entry {
                name: if name.is_empty() { "(no name)".into() } else { clean(&name, NAME) },
                runs: clean(&runs, RUNS),
                place: clean(&at, RUNS),
                // What takes a value away stops at the zero, and would take the one that is called only that.
                by_hand: name.contains('\0').then(|| "Its name has a zero in it, so that Windows itself mistakes it for another one. Only a program made for that can take it away.".into()),
                mark: mark(values.iter().flat_map(|(name, (kind, is))| [name.as_bytes(), if *kind == 1 { b"text" } else { b"else" }, is.as_slice()])),
                id: Id { at, key, ..Id::default() },
                content: Content::Registry(values),
                ..Entry::default()
            })?;
        }
        Ok(())
    }
}

/// The lines of an entry that stand one step in, up to its first list. What stands in a list is up to the program.
fn head<'a>(lines: &'a [&'a str]) -> impl Iterator<Item = &'a str> {
    lines.iter().skip(1).take_while(|line| !line.ends_with('{')).filter_map(|line| line.strip_prefix('\t')).filter(|line| !line.starts_with('\t'))
}

/// Whether the row wants this one.
fn listed(said: &Said, lines: &[&str]) -> bool {
    // Somebody can write a line of their own into a value, but only after the real one. And `..` can lead out again.
    let never = |form: &String| {
        let kind = form.split(' ').next().unwrap_or_default();
        [Some(lines[0].trim()), head(lines).find(|line| line.split(' ').next() == Some(kind))].into_iter().flatten().any(|line| fits(form, line).is_some() && !line.contains("/.."))
    };
    said.only.iter().all(|form| head(lines).any(|line| fits(form, line).is_some())) && !said.never.iter().any(never)
}

/// `$'it\'s'` as systemd writes it.
fn unquoted(text: &str) -> String {
    let Some(inner) = text.strip_prefix("$'").and_then(|text| text.strip_suffix('\'')) else { return text.into() };
    let (mut plain, mut letters) = (String::new(), inner.chars());
    while let Some(letter) = letters.next() {
        plain.push(match letter {
            '\\' => match letters.next() {
                Some('n') => '\n',
                Some('t') => '\t',
                Some(other) => other,
                None => '\\',
            },
            letter => letter,
        });
    }
    plain
}

/// Extracts every `{_}` span matched by `forms` across the entry in document order,
/// supporting multiline XML elements and decoding XML entities for `<Tag>{_}</Tag>` forms.
fn extract_every(lines: &[&str], forms: &[String]) -> Vec<String> {
    let pairs: Vec<(&str, &str, bool)> = forms
        .iter()
        .filter_map(|form| form.split_once("{_}"))
        .map(|(open, close)| (open, close, open.starts_with('<') && close.starts_with("</")))
        .collect();
    if pairs.is_empty() {
        return lines
            .iter()
            .filter_map(|line| forms.iter().find_map(|form| fits(form, line.trim())))
            .filter_map(|mut found| found.remove("_"))
            .collect();
    }
    let whole = lines.join("\n");
    let mut out = Vec::new();
    let mut at = 0usize;
    while at < whole.len() {
        let next = pairs
            .iter()
            .filter_map(|&(open, close, is_xml)| {
                let start = whole[at..].find(open)? + at;
                let inner_start = start + open.len();
                let inner_end = whole[inner_start..].find(close)? + inner_start;
                Some((start, inner_start, inner_end, inner_end + close.len(), is_xml))
            })
            .min_by_key(|&(start, ..)| start);
        let Some((_, inner_start, inner_end, after, is_xml)) = next else { break };
        let raw = &whole[inner_start..inner_end];
        let decoded = if is_xml { xml_unescape(raw) } else { raw.to_owned() };
        let trimmed = decoded.trim();
        if !trimmed.is_empty() {
            out.push(trimmed.to_owned());
        }
        at = after;
    }
    out
}

/// Single-pass XML entity decoder (never double-unescapes `&amp;lt;`).
fn xml_unescape(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut rest = raw;
    while let Some(amp) = rest.find('&') {
        out.push_str(&rest[..amp]);
        let after = &rest[amp + 1..];
        let decoded = after.find(';').and_then(|semi| {
            let entity = &after[..semi];
            let ch = match entity {
                "amp" => Some('&'),
                "lt" => Some('<'),
                "gt" => Some('>'),
                "quot" => Some('"'),
                "apos" => Some('\''),
                _ if entity.starts_with("#x") || entity.starts_with("#X") => {
                    u32::from_str_radix(&entity[2..], 16).ok().and_then(char::from_u32)
                }
                _ if entity.starts_with('#') => entity[1..].parse::<u32>().ok().and_then(char::from_u32),
                _ => None,
            }?;
            Some((ch, semi + 1))
        });
        if let Some((ch, consumed)) = decoded {
            out.push(ch);
            rest = &after[consumed..];
        } else {
            out.push('&');
            rest = after;
        }
    }
    out.push_str(rest);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extract_every_decodes_xml_entities_and_multiline_elements() {
        let lines = [
            "    <Exec>",
            "      <Command>C:\\Windows\\System32\\cmd.exe</Command>",
            "      <Arguments>/c echo &quot;a &amp; b&quot; &amp;lt;x&gt;",
            "      --flag=&#x31;</Arguments>",
            "    </Exec>",
        ];
        let forms = vec!["<Command>{_}</Command>".into(), "<Arguments>{_}</Arguments>".into()];
        let got = extract_every(&lines, &forms);
        assert_eq!(got.len(), 2);
        assert_eq!(got[0], r"C:\Windows\System32\cmd.exe");
        assert_eq!(got[1], "/c echo \"a & b\" &lt;x>\n      --flag=1");
    }
}

