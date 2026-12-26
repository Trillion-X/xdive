//! A person's own pictures, sounds and videos: copied into the data folder, each under the fingerprint of its bytes. What a
//! file is is read in the file, never believed from its name. The keeper knows them by a word, such as `picture:my-dog`.

use crate::state::sha256_hex;
use crate::voice::session_ws::realtime::{base64_decode, base64_encode};
use play_moments::keeper::{Keeper, Store};
use serde_json::{json, Map, Value};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

/// Beside `moments.sqlite`.
const FOLDER: &str = "moments-files";
const MB: u64 = 1024 * 1024;
const MOST_MS: u64 = 60_000;

/// How a file begins: at which byte, with what, and the ending it gets. The app and the Mac can play all of these.
const STARTS: [(&str, usize, &[u8], &str); 15] = [
    ("picture", 0, b"\x89PNG", "png"), ("picture", 0, b"\xff\xd8\xff", "jpg"), ("picture", 0, b"GIF8", "gif"), ("picture", 8, b"WEBP", "webp"),
    ("sound", 8, b"WAVE", "wav"), ("sound", 0, b"ID3", "mp3"), ("sound", 0, b"\xff\xfb", "mp3"), ("sound", 0, b"\xff\xf3", "mp3"), ("sound", 0, b"\xff\xf2", "mp3"),
    ("sound", 4, b"ftypM4A", "m4a"), ("sound", 8, b"AIFF", "aiff"), ("sound", 8, b"AIFC", "aiff"), ("sound", 0, b"fLaC", "flac"),
    ("video", 4, b"ftypqt", "mov"), ("video", 4, b"ftyp", "mp4"),
];

fn most(kind: &str) -> u64 {
    match kind {
        "picture" => 10 * MB,
        _ => 50 * MB,
    }
}

/// Copies `{file, name?}` in, and gives what the keeper takes. What is wrong is said for the person.
pub fn take(folder: &Path, ask: &Value) -> Result<Value, String> {
    let from = Path::new(ask["file"].as_str().unwrap_or_default());
    let Some(size) = from.metadata().ok().filter(|_| from.is_absolute()).filter(|file| file.is_file()).map(|file| file.len()) else {
        return Err("There is no such file.".into());
    };
    // Before it is read: somebody may drop a whole film.
    if size > most("video") {
        return Err(format!("That is {} MB. {} MB is the most.", size / MB, most("video") / MB));
    }
    let bytes = std::fs::read(from).map_err(|why| format!("That file can’t be read: {why}."))?;
    let Some((mut kind, _, _, ending)) = STARTS.into_iter().find(|(_, at, start, _)| bytes.get(*at..).is_some_and(|bytes| bytes.starts_with(start))) else {
        return Err("That is no picture, sound or video I know. PNG, JPEG, GIF, WebP, WAV, MP3, M4A, AIFF, FLAC, MP4 and MOV work.".into());
    };
    if size > most(kind) {
        return Err(format!("That is {} MB. A {kind} may be {} MB at most.", size / MB, most(kind) / MB));
    }
    let kept = format!("{FOLDER}/{}.{ending}", &sha256_hex(&bytes)[..24]);
    let to = folder.join(&kept);
    let is_new = !to.exists();
    if is_new {
        std::fs::create_dir_all(folder.join(FOLDER)).and_then(|_| std::fs::write(&to, &bytes)).map_err(|why| format!("It can’t be kept: {why}."))?;
    }
    let mut ms = Value::Null;
    if kind != "picture" {
        let long = length(&to).ok_or_else(|| format!("This Mac can’t play that {kind}.")).and_then(|(long, has_pictures)| {
            // An mp4 with no pictures in it is a sound.
            kind = if has_pictures { "video" } else { "sound" };
            if long > MOST_MS { Err(format!("That is {} seconds long. A {kind} may be {} at most.", long / 1000, MOST_MS / 1000)) } else { Ok(long) }
        });
        if long.is_err() && is_new {
            let _ = std::fs::remove_file(&to);
        }
        ms = json!(long?);
    }
    let name = ask["name"].as_str().map(str::trim).filter(|name| !name.is_empty()).map_or_else(|| in_words(from), str::to_string);
    Ok(json!({ "kind": kind, "name": name, "file": kept, "ms": ms }))
}

/// How long it is, and whether there is something to see. The Mac itself reads it, so what it can't play is found out here.
fn length(file: &Path) -> Option<(u64, bool)> {
    let said = Command::new("/usr/bin/avmediainfo").arg(file).stdin(Stdio::null()).stderr(Stdio::null()).output().ok()?;
    let said = String::from_utf8_lossy(&said.stdout).into_owned();
    let seconds: f64 = said.lines().find_map(|line| line.strip_prefix("Duration: "))?.split(' ').next()?.parse().ok()?;
    (seconds > 0.0).then_some(((seconds * 1000.0).round() as u64, said.contains("'vide'")))
}

/// `my_dog-final.png` as a person would say it.
fn in_words(file: &Path) -> String {
    let name = file.file_stem().unwrap_or_default().to_string_lossy().into_owned();
    let words = name.split(|c: char| c.is_whitespace() || "_.-".contains(c)).filter(|word| !word.is_empty()).collect::<Vec<_>>().join(" ");
    let mut letters = words.chars();
    letters.next().map_or_else(|| "Mine".to_string(), |first| first.to_uppercase().chain(letters).collect())
}

/// Gives a `moment:play` the pieces of theirs that it uses: where the files are (`pieces`: `{"picture:my-dog": "/the/path"}`)
/// and their rows (`data`: `{"pictures": {"my-dog": …}}`), which the core that draws can't know.
pub fn hand_over<'a, S: Store>(folder: &Path, keeper: &Keeper<S>, plays: impl Iterator<Item = &'a mut Value>) {
    let mut plays = plays.peekable();
    if plays.peek().is_none() {
        return;
    }
    let own = keeper.pieces();
    for play in plays {
        let words = play.to_string();
        let (mut pieces, mut data) = (json!({}), json!({}));
        for (table, rows) in own.as_object().into_iter().flatten() {
            for (id, row) in rows.as_object().into_iter().flatten() {
                let word = format!("{}:{id}", table.trim_end_matches('s'));
                if words.contains(&format!("\"{word}\"")) {
                    pieces[word] = json!(folder.join(row["file"].as_str().unwrap_or_default()));
                    data[table][id] = row.clone();
                }
            }
        }
        (play["pieces"], play["data"]) = (pieces, data);
    }
}

/// The pictures of theirs that go to a friend, as bytes. Without its file one is left out, and then the row can't go.
pub fn along(folder: &Path, pictures: Map<String, Value>) -> Value {
    let read = |(word, row): (String, Value)| Some((word, json!(base64_encode(&std::fs::read(folder.join(row["file"].as_str()?)).ok()?))));
    let read: Map<String, Value> = pictures.into_iter().filter_map(read).collect();
    if read.is_empty() { Value::Null } else { Value::Object(read) }
}

/// Pictures that came with a friend's moment. They are files only while it plays: the app loads nothing but files.
pub struct FromFriends {
    folder: PathBuf,
    /// Which run each one is for.
    files: Vec<(String, PathBuf)>,
}

impl FromFriends {
    /// What was left when the service ended goes first.
    pub fn open(folder: &Path) -> FromFriends {
        let folder = folder.join("moments-from-friends");
        let _ = std::fs::remove_dir_all(&folder);
        FromFriends { folder, files: Vec::new() }
    }

    /// Takes away those of runs that are over, and gives each of these its own as files (`pieces`) and as rows (`data`).
    pub fn lay<S: Store>(&mut self, keeper: &Keeper<S>, plays: Vec<&mut Value>) {
        self.files.retain(|(run_key, file)| keeper.plays(run_key) || std::fs::remove_file(file).is_err() && file.exists());
        for play in plays {
            // A game is known by its id, which the core let in only as letters, numbers and dashes.
            let run_key = play["run_key"].as_str().or_else(|| play["id"].as_str()).unwrap_or_default().to_string();
            let (mut pieces, mut pictures) = (json!({}), json!({}));
            for (n, (word, bytes)) in play["pieces"].as_object().into_iter().flatten().enumerate() {
                let Some(bytes) = bytes.as_str().and_then(|bytes| base64_decode(bytes).ok()) else { continue };
                let file = self.folder.join(format!("{run_key}.{n}"));
                if std::fs::create_dir_all(&self.folder).and_then(|_| std::fs::write(&file, bytes)).is_ok() {
                    pieces[word] = json!(file);
                    pictures[word.trim_start_matches("picture:")] = json!({ "words": "A picture of theirs", "wide_by_tall": 1, "own": true });
                    self.files.push((run_key.clone(), file));
                }
            }
            (play["pieces"], play["data"]) = (pieces, json!({ "pictures": pictures }));
        }
    }
}
