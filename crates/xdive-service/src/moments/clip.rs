//! “Clip that”: the recorder writes its last seconds to a file, the end of that file is kept as a piece of theirs, and a row is
//! made that plays it. It only ever makes and keeps: sending, saving and sharing stay with the person's own press.
//! Numbers and words: `read-data/clips.json`.

use super::{files, now, refused, Moments};
use crate::state::{ServiceError, ServiceState};
use serde_json::{json, Map, Value};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::Ordering;
use std::time::Duration;

const ROWS: &str = include_str!("../../read-data/clips.json");
/// What a moment tells when it wants a clip.
pub const SWITCH: &str = "clip-the-last";
pub const WANTED: &str = "clip.wanted";
const MB: u64 = 1024 * 1024;

/// The rows this service has, with what a file beside the person's moments changes.
fn rows(folder: &Path) -> Value {
    let mut rows: Value = serde_json::from_str(ROWS).expect("read-data/clips.json");
    let own = std::fs::read(folder.join("clips.json")).ok().and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok());
    for (name, value) in own.as_ref().and_then(Value::as_object).into_iter().flatten() {
        rows[name.as_str()] = value.clone();
    }
    rows
}

fn say(rows: &Value, why: &str) -> String {
    rows["say"][why].as_str().unwrap_or_default().to_string()
}

/// Only the local recorder that accepts the save request can provide the last seconds.
/// Connecting without sending a request never creates a recording.
pub fn available(folder: &Path) -> bool {
    let rows = rows(folder);
    let address = rows["address"].as_str().and_then(|url| url.strip_prefix("http://"))
        .and_then(|rest| rest.split('/').next()).and_then(|host| host.parse::<std::net::SocketAddr>().ok());
    address.is_some_and(|addr| addr.ip().is_loopback() && std::net::TcpStream::connect_timeout(&addr, Duration::from_millis(100)).is_ok())
}

/// Only a generated file and its two derivatives, never the recorder's source.
pub fn discard(folder: &Path, file: &Value) -> Result<(), String> {
    let path = Path::new(file.as_str().unwrap_or_default());
    let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or_default();
    let root = folder.join("moments-files");
    if path.parent() != Some(Path::new("moments-files")) || stem.len() != 24 || !stem.bytes().all(|b| b.is_ascii_hexdigit())
        || path.extension().and_then(|s| s.to_str()) != Some("mp4") || root.is_symlink() {
        return Err("This clip is outside the recordings folder.".into());
    }
    let video = folder.join(path);
    for file in [video.with_extension("wav"), video.with_extension("still.png"), video] {
        if let Err(why) = std::fs::remove_file(file) {
            if why.kind() != std::io::ErrorKind::NotFound { return Err(format!("The clip could not be removed. {why}")); }
        }
    }
    Ok(())
}

#[derive(Debug)]
struct Failed {
    words: String,
}

fn failed(rows: &Value, why: &str) -> Failed {
    Failed { words: say(rows, why) }
}

/// One at a time: a second “clip that” while the first is on its way is the same wish.
struct Making<'a>(&'a Moments);

impl<'a> Making<'a> {
    fn begin(moments: &'a Moments) -> Option<Self> {
        (!moments.clipping.swap(true, Ordering::AcqRel)).then(|| Making(moments))
    }
}

impl Drop for Making<'_> {
    fn drop(&mut self) {
        self.0.clipping.store(false, Ordering::Release);
    }
}

/// The app may wait for its row or hear `moment:clipped`.
pub fn clip(state: &ServiceState, ask: &Value) -> Result<Value, ServiceError> {
    if ask["wait"] != true {
        return Ok(in_the_background(state, ask));
    }
    let moments = state.moments();
    let Some(_one) = Making::begin(moments) else { return Err(ServiceError::BadRequest(say(&rows(&moments.folder), "busy"))) };
    make(state, ask).map_err(|why| ServiceError::BadRequest(why.words))
}

/// A moment said `clip.wanted`, or the app asked: nobody waits for the answer, the card or the reason comes when it is there.
pub fn in_the_background(state: &ServiceState, ask: &Value) -> Value {
    let Some(service) = state.moments().service.get().cloned() else { return json!({ "ok": false }) };
    let ask = ask.clone();
    let started = std::thread::Builder::new().name("xdive-clip".into()).spawn(move || {
        let Some(state) = service.upgrade() else { return };
        made_or_said(&state, &ask);
    });
    json!({ "ok": started.is_ok() })
}

fn made_or_said(state: &ServiceState, ask: &Value) {
    let moments = state.moments();
    let Some(_one) = Making::begin(moments) else { return };
    if let Err(why) = make(state, ask) {
        state.broadcast_ws(&json!({ "type": "moment:clip-failed", "words": why.words }));
    }
}

fn make(state: &ServiceState, ask: &Value) -> Result<Value, Failed> {
    let moments = state.moments();
    let rows = rows(&moments.folder);
    let most = rows["most_seconds"].as_f64().unwrap_or(90.0);
    let seconds = ask["seconds"].as_f64().or(rows["seconds"].as_f64()).unwrap_or(30.0).clamp(1.0, most);
    if !moments.lock().keeper.explicitly_on(SWITCH) { return Err(failed(&rows, "off")); }
    let written = written_by_recorder(&rows)?;
    let at = now();
    let folder = moments.folder.join("moments-files");
    std::fs::create_dir_all(&folder).map_err(|_| failed(&rows, "rubbish"))?;
    let cut = Scrap(folder.join(format!(".clip-{}.mp4", at.ms)));
    cut_the_end(&rows, &written, &cut.0, seconds)?;
    let name = ask["name"].as_str().map(str::trim).filter(|name| !name.is_empty()).map_or_else(|| {
        rows["name"].as_str().unwrap_or("{time}").replace("{time}", &time_of_day(at.ms.div_euclid(60_000) + at.ahead as i64))
    }, str::to_string);
    let most_bytes = rows["most_mb"].as_u64().unwrap_or(700) * MB;
    // A cut begins on a whole frame, so it may be a little longer than asked.
    let mut piece = files::take_within(&moments.folder, &json!({ "file": cut.0, "name": name }), Some((most_bytes, (most as u64 + 5) * 1000)))
        .ok()
        .filter(|piece| piece["kind"] == "video")
        .ok_or_else(|| failed(&rows, "rubbish"))?;
    piece["recording"] = json!(true);
    let broken = |why: ServiceError| Failed { words: why.message().to_string() };
    let kept = moments.work(state, |keeper, now, out| keeper.op("moment:piece", &piece, None, now, out)).map_err(|why| broken(refused(why)))?;

    let mut row = rows["row"].clone();
    row["name"] = json!(name);
    row["do"][0]["play"] = kept["value"].clone();
    let mut made = moments.work(state, |keeper, now, out| keeper.op("moments_make", &json!({ "row": row }), None, now, out)).map_err(|why| broken(refused(why)))?;
    // With the piece itself, so the app knows the file before anything plays it.
    let mut theirs = json!({ "videos": {} });
    theirs["videos"][kept["id"].as_str().unwrap_or_default()] = kept["row"].clone();
    state.broadcast_ws(&json!({ "type": "moment:clipped", "id": made["id"], "row": made["row"], "by_ai": false, "data": theirs }));
    made["video"] = kept["value"].clone();
    Ok(made)
}

/// A file that is gone again when this is.
struct Scrap(PathBuf);

impl Drop for Scrap {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

/// Asks the recorder for its last seconds, and gives the file it wrote.
fn written_by_recorder(rows: &Value) -> Result<PathBuf, Failed> {
    let wait = rows["answers_in_s"].as_u64().unwrap_or(20).max(1);
    let answer = Command::new("curl")
        .args(["-sS", "--noproxy", "*", "--max-filesize", "1000000", "--max-time"]).arg(wait.to_string())
        .args(["-H", "Content-Type: application/json", "--data-binary"]).arg(rows["request"].to_string())
        .arg(rows["address"].as_str().unwrap_or_default())
        .stdin(Stdio::null()).stderr(Stdio::null()).output()
        .map_err(|_| failed(rows, "absent"))?;
    match answer.status.code() {
        Some(0) => {}
        // 6 and 7: nobody is there. 28: it never answered.
        Some(6 | 7) => return Err(failed(rows, "absent")),
        Some(28) => return Err(failed(rows, "silent")),
        _ => return Err(failed(rows, "rubbish")),
    }
    let said: Value = serde_json::from_slice(&answer.stdout).map_err(|_| failed(rows, "rubbish"))?;
    let Some(file) = said["clip"]["source_file"].as_str() else {
        // It answered, and said there is nothing to keep.
        return Err(failed(rows, if said["clip"].is_object() { "nothing" } else { "rubbish" }));
    };
    let file = PathBuf::from(file);
    let most = rows["most_source_mb"].as_u64().unwrap_or(2000) * MB;
    let is_there = file.is_absolute() && file.metadata().is_ok_and(|held| held.is_file() && held.len() > 0 && held.len() <= most);
    if !is_there {
        return Err(failed(rows, "rubbish"));
    }
    Ok(file)
}

/// The program of a tool row, where it is on this computer.
fn program(tool: &Value) -> Option<PathBuf> {
    let name = tool["program"].as_str()?;
    tool["in"].as_array()?.iter().filter_map(Value::as_str).map(|folder| Path::new(folder).join(name)).find(|path| path.is_file())
}

fn words(tool: &Value, fill: &[(&str, String)]) -> Vec<String> {
    let words = tool["words"].as_array().into_iter().flatten().filter_map(Value::as_str);
    words.map(|word| fill.iter().fold(word.to_string(), |word, (name, value)| word.replace(&format!("{{{name}}}"), value))).collect()
}

/// Runs a program, and stops it when it takes longer than `wait`. Gives what it printed, when it ended well.
fn ran(program: &Path, words: &[String], wait: Duration) -> Option<String> {
    let mut child = Command::new(program).args(words).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().ok()?;
    let until = std::time::Instant::now() + wait;
    while child.try_wait().ok()?.is_none() {
        if std::time::Instant::now() > until {
            let _ = child.kill();
            let _ = child.wait();
            return None;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    let done = child.wait_with_output().ok()?;
    done.status.success().then(|| String::from_utf8_lossy(&done.stdout).into_owned())
}

/// How long the file is, in seconds: as the Mac reads it, or as the tool for that says.
fn seconds_long(rows: &Value, file: &Path) -> Option<f64> {
    let wait = Duration::from_secs(10);
    let mac = ran(Path::new("/usr/bin/avmediainfo"), &[file.to_string_lossy().into_owned()], wait)
        .and_then(|said| said.lines().find_map(|line| line.strip_prefix("Duration: "))?.split(' ').next()?.parse::<f64>().ok())
        .filter(|seconds| *seconds > 0.0);
    mac.or_else(|| {
        let tool = &rows["seconds_long"];
        ran(&program(tool)?, &words(tool, &[("from", file.to_string_lossy().into_owned())]), wait)?.trim().parse().ok()
    })
}

fn cut_the_end(rows: &Value, from: &Path, to: &Path, seconds: f64) -> Result<(), Failed> {
    let ending = from.extension().unwrap_or_default().to_string_lossy().to_lowercase();
    let long = seconds_long(rows, from);
    if let Some(long) = long.filter(|long| *long > rows["most_source_s"].as_f64().unwrap_or(900.0)) {
        let words = say(rows, "too_long").replace("{minutes}", &((long / 60.0).round() as u64).to_string());
        return Err(Failed { words });
    }
    let reads = |tool: &&Value| tool["reads"].as_array().is_some_and(|reads| reads.iter().any(|read| read.as_str() == Some(ending.as_str())));
    let mut tools = rows["tools"].as_array().into_iter().flatten().filter(reads).filter_map(|tool| Some((tool, program(tool)?))).peekable();
    if tools.peek().is_none() {
        return Err(Failed { words: say(rows, "cannot_cut").replace("{ending}", &ending) });
    }
    let fill = [
        ("from", from.to_string_lossy().into_owned()),
        ("to", to.to_string_lossy().into_owned()),
        ("seconds", format!("{:.3}", long.map_or(seconds, |long| seconds.min(long)))),
        ("start", format!("{:.3}", long.map_or(0.0, |long| (long - seconds).max(0.0)))),
    ];
    for (tool, program) in tools {
        if ran(&program, &words(tool, &fill), Duration::from_secs(60)).is_some() && to.metadata().is_ok_and(|made| made.len() > 0) {
            return Ok(());
        }
        let _ = std::fs::remove_file(to);
    }
    Err(failed(rows, "rubbish"))
}

/// “12:52 PM”, from the minutes since 1970 where the person is.
fn time_of_day(minutes: i64) -> String {
    let of_day = minutes.rem_euclid(24 * 60);
    let (hour, minute) = (of_day / 60, of_day % 60);
    format!("{}:{minute:02} {}", (hour + 11) % 12 + 1, if hour < 12 { "AM" } else { "PM" })
}

/// The seconds a moment asked for, out of what it told.
pub fn asked_by(event: &Map<String, Value>) -> Value {
    json!({ "seconds": event.get("seconds") })
}

#[cfg(test)]
#[path = "clip_tests.rs"]
mod tests;
