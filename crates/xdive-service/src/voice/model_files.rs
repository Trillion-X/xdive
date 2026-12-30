//! `xdive-service speech-model status|install ID [GIVES]|remove ID`: the files this Mac needs to hear and to speak
//! from the shelf. Status reports `ID ready|missing` and `ID:GIVES bytes`; install reports progress and then
//! `ready` or `error <plain words>`. With GIVES, only that group is installed. `hearing` includes every group
//! except `speaking`.

use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use serde_json::{json, Value};

use super::own_voice;
use super::stt_registry::SttRegistry;

const SPEAKING: &str = "speaking";
const HEARING: &str = "hearing";
// The runtime downloads only files named by the bundled or verified shelf.
pub(super) fn validate_downloads(models: &Value) -> Result<(), String> {
    use std::path::Component;
    let safe = |path: &Value| path.as_str().is_some_and(|path| {
        !path.is_empty() && !path.contains(['\\', ':'])
            && Path::new(path).components().all(|part| matches!(part, Component::Normal(_)))
    });
    let Some(models) = models.as_object() else {
        return Err("The shelf must list its downloads by ID.".into());
    };
    for (id, model) in models {
        if model["voice_bytes"].as_u64().unwrap_or(0) > 0
            && model != &super::shelf::bundled()["downloads"][id]
        {
            return Err("Only the app’s bundled shelf can install its own speech program.".into());
        }
        let files_ok = model["groups"].as_array().is_some_and(|groups| groups.iter().all(|group| {
            safe(&group["to"]) && group["gives"].as_str().is_some_and(|name| !name.is_empty())
                && group["from"].as_str().is_some_and(|url| {
                    url.ends_with('/') && !url.contains(['?', '#'])
                        && url.bytes().all(|byte| byte.is_ascii_graphic())
                        && crate::endpoint_cfg::parse_http_or_https_url(url).is_some_and(|endpoint| endpoint.is_https)
                })
                && group["files"].as_array().is_some_and(|files| files.iter().all(|file| {
                    safe(&file[0]) && file[0].as_str().is_some_and(|name| {
                        !name.contains(['?', '#', '%']) && name.bytes().all(|byte| byte.is_ascii_graphic())
                    })
                        && file[1].as_u64().is_some_and(|bytes| bytes > 0)
                        && file[2].as_str().is_some_and(|hash| hash.len() == 64 && hash.bytes().all(|byte| {
                            byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte)
                        }))
                }))
        }));
        let remove_ok = model["remove"].as_array().is_some_and(|folders| folders.iter().all(|folder| {
            safe(folder) && groups(model).any(|group| {
                Path::new(group["to"].as_str().unwrap_or_default()).starts_with(folder.as_str().unwrap_or_default())
            })
        }));
        if !files_ok || !remove_ok {
            return Err(format!("The shelf has an invalid download for {id}."));
        }
    }
    Ok(())
}

/// Where installed models live. The service looks here first.
pub fn models_dir() -> PathBuf {
    let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("/tmp"));
    home.join("Library/Application Support/xdive/models")
}

fn groups(model: &Value) -> impl Iterator<Item = &Value> {
    model["groups"].as_array().into_iter().flatten()
}

/// Named readiness checks handle files a runtime already found elsewhere.
fn have(model: &Value, gives: &str) -> bool {
    let Some(group) = groups(model).find(|group| group["gives"] == gives) else { return true };
    let ready = match group["ready_when"].as_str() {
        Some("hearing_engine") => {
            SttRegistry::load_from_roots(&[]).engines().iter()
                .any(|engine| model["hears"] == engine.id.as_str() && engine.ears.is_installed())
        }
        Some("speech_start_detector") => super::discover_silero_onnx().is_some(),
        Some("turn_end_detector") => super::SmartTurnOnnxScorer::discover_model_path().is_some(),
        Some("speaker_detector") => super::discover_wespeaker_path().is_some(),
        Some("bundled_speech") => own_voice::have(),
        _ => false,
    };
    ready || (model["voice_bytes"].as_u64().unwrap_or(0) == 0 || gives != SPEAKING)
        && group["files"].as_array().is_some_and(|rows| !rows.is_empty() && rows.iter().all(|file| {
            fs::metadata(models_dir().join(group["to"].as_str().unwrap_or_default())
                .join(file[0].as_str().unwrap_or_default()))
                .is_ok_and(|meta| meta.is_file() && meta.len() == file[1].as_u64().unwrap_or(0))
        }))
}

fn is_part_of(group: &str, gives: &str) -> bool {
    group == gives || (gives == HEARING && group != SPEAKING)
}

struct File {
    url: String,
    path: PathBuf,
    bytes: u64,
    sha256: String,
}

impl File {
    /// Where it grows until it's whole and checked.
    fn part(&self) -> PathBuf {
        self.path.with_file_name(format!("{}.part", self.path.file_name().unwrap_or_default().to_string_lossy()))
    }

    /// How much of it came before a download broke off.
    fn had(&self) -> u64 {
        fs::metadata(self.part()).map_or(0, |m| m.len())
    }
}

const NO_ROOM: &str = "There is not enough space on this Mac. The download needs about 1 GB.";
/// What stays free beside a download.
const SPARE: u64 = 100_000_000;

/// How many bytes still fit on the disk of this folder. Nobody can say: it's tried.
fn room(folder: &Path) -> u64 {
    let out = Command::new("/bin/df").arg("-Pk").arg(folder).output();
    let out = out.map(|o| String::from_utf8_lossy(&o.stdout).to_string()).unwrap_or_default();
    let words: Vec<_> = out.lines().nth(1).unwrap_or_default().split_whitespace().collect();
    let used = words.iter().position(|word| word.ends_with('%')).unwrap_or(0);
    words.get(used.wrapping_sub(1)).and_then(|free| free.parse::<u64>().ok()).map_or(u64::MAX, |kb| kb * 1024)
}

/// What wouldn't fit isn't even begun. It would fill somebody's disk, be thrown away, and be fetched again at the next try.
fn fits(files: &[File], voice: u64, room: u64) -> Result<(), String> {
    let to_come = files.iter().map(|f| f.bytes.saturating_sub(f.had())).sum::<u64>() + voice;
    if room < to_come + SPARE { Err(NO_ROOM.into()) } else { Ok(()) }
}

fn missing_files(model: &Value, dir: &Path, have: impl Fn(&str) -> bool) -> Vec<File> {
    let text = |v: &Value| v.as_str().unwrap_or_default().to_string();
    let mut files = Vec::new();
    for group in groups(model) {
        if have(group["gives"].as_str().unwrap_or_default()) {
            continue;
        }
        for file in group["files"].as_array().into_iter().flatten() {
            files.push(File {
                url: text(&group["from"]) + file[0].as_str().unwrap_or_default(),
                path: dir.join(text(&group["to"])).join(text(&file[0])),
                bytes: file[1].as_u64().unwrap_or(0),
                sha256: text(&file[2]),
            });
        }
    }
    files
}

/// What a group still has to bring, the voice program's own files included.
fn bytes_to_come(model: &Value, gives: &str, dir: &Path, have: impl Fn(&str) -> bool) -> u64 {
    let is_here = |group: &str| !is_part_of(group, gives) || have(group);
    let own = if is_here(SPEAKING) { 0 } else { model["voice_bytes"].as_u64().unwrap_or(0) };
    own + missing_files(model, dir, is_here).iter().map(|file| file.bytes).sum::<u64>()
}

/// What xdive can fetch for the engine that `whose` ("hears" or "speaks") names, for Settings. Null: nothing, or it is all here.
pub fn download(whose: &str, engine: &str) -> Value {
    download_of(&super::shelf::current()["downloads"], whose, engine, &models_dir(), have)
}

fn download_of(all: &Value, whose: &str, engine: &str, dir: &Path, have: impl Fn(&Value, &str) -> bool) -> Value {
    let Some((id, model)) = all.as_object().into_iter().flatten().find(|(_, model)| model[whose] == engine) else { return Value::Null };
    let gives = if whose == "hears" { HEARING } else { SPEAKING };
    match bytes_to_come(model, gives, dir, |group| have(model, group)) {
        0 => Value::Null,
        bytes => json!({ "model": id, "gives": gives, "bytes": bytes }),
    }
}

fn sha256(path: &Path) -> Option<String> {
    let mut file = fs::File::open(path).ok()?;
    // outside protocol: Hugging Face LFS SHA-256 artifact digests.
    let mut digest = ring::digest::Context::new(&ring::digest::SHA256);
    let mut chunk = vec![0; 256 * 1024];
    loop {
        let size = file.read(&mut chunk).ok()?;
        if size == 0 { break; }
        digest.update(&chunk[..size]);
    }
    Some(digest.finish().as_ref().iter().map(|byte| format!("{byte:02x}")).collect())
}

/// Writes on where `to` ends, and says how long it is then.
fn save(mut from: impl Read, to: &Path, mut saved: u64, mut progress: impl FnMut(u64)) -> std::io::Result<u64> {
    let mut file = fs::File::options().create(true).append(true).open(to)?;
    let mut chunk = vec![0; 256 * 1024];
    loop {
        let n = from.read(&mut chunk)?;
        if n == 0 {
            return Ok(saved);
        }
        file.write_all(&chunk[..n])?;
        saved += n as u64;
        progress(saved);
    }
}

/// Downloads what is missing. A file counts only once its hash matches, and only then gets its real name,
/// so a stopped download never looks installed. What came until then is kept, and the next try goes on from there.
fn install(files: &[File], mut progress: impl FnMut(f64)) -> Result<(), String> {
    let total = files.iter().map(|f| f.bytes).sum::<u64>().max(1);
    let mut done = 0;
    for f in files {
        let name = f.path.file_name().unwrap_or_default().to_string_lossy().to_string();
        if fs::metadata(&f.path).is_ok_and(|m| m.len() == f.bytes) && sha256(&f.path).as_deref() == Some(&f.sha256) {
            done += f.bytes;
            continue;
        }
        let folder = f.path.parent().ok_or("That file has no folder.")?;
        fs::create_dir_all(folder).map_err(|e| format!("Could not make the folder for {name}: {e}"))?;
        let part = f.part();
        if f.had() > f.bytes {
            let _ = fs::remove_file(&part);
        }
        let had = f.had();
        // What is as long as it should be was only stopped before it could be checked.
        if had < f.bytes {
            // curl hands the bytes over instead of writing the file, so it stops when this process does (Cancel). A line that brings
            // nothing anymore for a while counts as cut, and nobody can send more than the file is long.
            let mut curl = Command::new("/usr/bin/curl")
                .args(["-fsSL", "--proto", "=https,file", "--proto-redir", "=https", "--connect-timeout", "20", "--speed-limit", "1", "--speed-time", "20"])
                .args(["-C", &had.to_string(), &f.url])
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .spawn()
                .map_err(|e| format!("Could not start the download: {e}"))?;
            let comes = curl.stdout.take().map(|from| from.take(f.bytes - had + 1));
            let copied = comes.map(|from| save(from, &part, had, |n| progress((done + n) as f64 / total as f64)));
            let cannot_go_on = curl.wait().is_ok_and(|ended| matches!(ended.code(), Some(33 | 36)));
            match copied {
                Some(Ok(n)) if n == f.bytes => {}
                Some(Err(e)) => {
                    let _ = fs::remove_file(&part);
                    return Err(match e.raw_os_error() {
                        Some(28) => NO_ROOM.into(),
                        _ => format!("Could not save {name}: {e}"),
                    });
                }
                _ => {
                    if cannot_go_on {
                        let _ = fs::remove_file(&part);
                    }
                    return Err("The download stopped. Check your connection.".into());
                }
            }
        }
        if sha256(&part).as_deref() != Some(&f.sha256) {
            let _ = fs::remove_file(&part);
            return Err(format!("The downloaded file {name} is not the expected one. Try again."));
        }
        fs::rename(&part, &f.path).map_err(|e| format!("Could not save {name}: {e}"))?;
        done += f.bytes;
        progress(done as f64 / total as f64);
    }
    Ok(())
}

/// 100 is said when all of it is here, and not a moment earlier: the last 35 KB of 700 MB are missing at 99.995.
fn percent(p: f64) -> i32 {
    (p * 100.0 + 1e-8).floor() as i32
}

fn lock_models() -> Result<fs::File, String> {
    let dir = models_dir();
    fs::create_dir_all(&dir)
        .and_then(|()| fs::File::options().create(true).truncate(false).write(true).open(dir.join(".one-at-a-time")))
        .and_then(|lock| { lock.lock()?; Ok(lock) })
        .map_err(|e| format!("Could not open the models folder: {e}"))
}

/// Runs the subcommand and returns the exit code.
pub fn run(args: &[String]) -> i32 {
    let catalog = super::shelf::current();
    let all = &catalog["downloads"];
    let say = |line: String| {
        let mut out = std::io::stdout();
        // A closed pipe means nobody is reading any more.
        if writeln!(out, "{line}").and_then(|()| out.flush()).is_err() {
            std::process::exit(1);
        }
    };
    let model = args.get(1).and_then(|id| all.get(id));
    match (args.first().map(String::as_str), model) {
        (Some("status"), _) => {
            for (id, model) in all.as_object().into_iter().flatten() {
                let have = |group: &str| have(model, group);
                let ready = missing_files(model, &models_dir(), have).is_empty();
                say(format!("{id} {}", if ready { "ready" } else { "missing" }));
                for gives in groups(model).filter_map(|group| group["gives"].as_str()).chain([HEARING]) {
                    say(format!("{id}:{gives} {}", bytes_to_come(model, gives, &models_dir(), have)));
                }
            }
            0
        }
        (Some("install"), Some(model)) => {
            let _one_at_a_time = match lock_models() {
                Ok(lock) => lock,
                Err(error) => { say(format!("error {error}")); return 1; }
            };
            let mut last = -1;
            let mut progress = |p: f64| {
                let percent = percent(p);
                if percent > last {
                    last = percent;
                    say(format!("progress {:.2}", f64::from(percent) / 100.0));
                }
            };
            let only = args.get(2).map(String::as_str);
            if only.is_some_and(|name| name != HEARING && !groups(model).any(|group| group["gives"] == name)) {
                say("error xdive does not know that group of files.".into());
                return 2;
            }
            let have = |group: &str| only.is_some_and(|only| !is_part_of(group, only)) || have(model, group);
            // The voice program gets most of its own files, after the listed ones.
            let files = missing_files(model, &models_dir(), have);
            let listed = files.iter().map(|f| f.bytes).sum::<u64>() as f64;
            let voice = if have(SPEAKING) { 0.0 } else { model["voice_bytes"].as_f64().unwrap_or(0.0) };
            let part = listed / (listed + voice).max(1.0);
            let fits = fits(&files, voice as u64, room(&models_dir()));
            let result = fits.and_then(|()| install(&files, |p| progress(p * part))).and_then(|()| match voice {
                0.0 => Ok(()),
                _ => own_voice::install(|p| progress(part + p * (1.0 - part))),
            });
            match result {
                Ok(()) => say("ready".into()),
                Err(why) => {
                    say(format!("error {why}"));
                    return 1;
                }
            }
            0
        }
        (Some("remove"), Some(model)) => {
            let _one_at_a_time = match lock_models() {
                Ok(lock) => lock,
                Err(error) => { say(format!("error {error}")); return 1; }
            };
            for folder in model["remove"].as_array().into_iter().flatten() {
                match fs::remove_dir_all(models_dir().join(folder.as_str().expect("checked by a test"))) {
                    Err(e) if e.kind() != std::io::ErrorKind::NotFound => {
                        say(format!("error Could not remove the model: {e}"));
                        return 1;
                    }
                    _ => {}
                }
            }
            0
        }
        (Some("install" | "remove"), None) => {
            say("error xdive does not know that model.".into());
            2
        }
        _ => {
            eprintln!("usage: xdive-service speech-model status | install ID [GIVES] | remove ID");
            2
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Both lists name the same engines, or Settings would offer nothing.
    #[test]
    fn who_a_model_is_for_is_somebody_xdive_knows() {
        let all = &super::super::shelf::bundled()["downloads"];
        let hears = SttRegistry::load_from_json_str(crate::voice::EMBEDDED_FALLBACK_VOICE_ENGINES_JSON).unwrap().engines();
        let speaks: Value = serde_json::from_str(include_str!("../../../../tools/talk-to-my-ais-by-voice/read-data/tts-engines.json")).unwrap();
        for model in all.as_object().unwrap().values() {
            assert!(hears.iter().any(|engine| model["hears"] == engine.id.as_str()));
            assert!(speaks["engines"].as_array().unwrap().iter().any(|engine| engine["id"] == model["speaks"]));
        }
    }

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("xdive-model-files-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn every_listed_file_is_pinned_and_stays_in_the_models_folder() {
        let all = &super::super::shelf::bundled()["downloads"];
        validate_downloads(all).unwrap();
        for (id, model) in all.as_object().unwrap() {
            let files = missing_files(model, Path::new("/m"), |_| false);
            assert!(!files.is_empty(), "{id}");
            assert!(model["voice_bytes"].as_f64().unwrap() > 0.0);
            for f in &files {
                assert!(f.url.starts_with("https://huggingface.co/") && !f.url.contains("/main/"), "{}", f.url);
                assert!(f.path.starts_with("/m") && !f.path.to_string_lossy().contains(".."), "{:?}", f.path);
                assert!(f.bytes > 0 && f.sha256.len() == 64, "{}", f.url);
            }
            let remove: Vec<_> = model["remove"].as_array().unwrap().iter().map(|r| r.as_str().unwrap()).collect();
            assert!(remove.contains(&super::super::shelf::bundled()["bundled_speech_folder"].as_str().unwrap()));
            for folder in remove {
                assert!(!folder.is_empty() && files.iter().any(|f| f.path.starts_with(Path::new("/m").join(folder))));
            }
            // The voice alone, and all of it.
            let of = |have: bool| bytes_to_come(model, SPEAKING, Path::new("/m"), |_| have);
            assert!(of(true) == 0 && (150_000_000..200_000_000).contains(&of(false)), "{}", of(false));
            // Everything but the voice.
            let hearing = |have: &'static str| bytes_to_come(model, HEARING, Path::new("/m"), |g| g == have);
            assert_eq!(hearing(""), files.iter().map(|f| f.bytes).sum::<u64>() - (of(false) - model["voice_bytes"].as_u64().unwrap()));
            assert_eq!(hearing(SPEAKING), hearing(""));
            assert!(hearing("speech to text") < hearing(""));
            // Settings know what can be fetched for whom, and nothing is offered twice.
            let offer = |whose: &str, is_here: bool| download_of(all, whose, model[whose].as_str().unwrap(), Path::new("/m"), |_, _| is_here);
            assert_eq!(offer("hears", false), json!({ "model": id, "gives": "hearing", "bytes": hearing("") }));
            assert_eq!(offer("speaks", false), json!({ "model": id, "gives": "speaking", "bytes": of(false) }));
            assert_eq!(offer("hears", true), Value::Null);
            // What this Mac already has is not fetched again.
            assert_eq!(missing_files(model, Path::new("/m"), |g| g != "when speech starts").len(), 1);
            assert!(missing_files(model, Path::new("/m"), |_| true).is_empty());
        }
    }

    #[test]
    fn a_file_counts_only_when_its_hash_matches() {
        let dir = scratch("hash");
        fs::write(dir.join("from"), b"hello").unwrap();
        let file = |sha: &str| File {
            url: format!("file://{}", dir.join("from").display()),
            path: dir.join("m/model.onnx"),
            bytes: 5,
            sha256: sha.into(),
        };
        let right = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";
        let why = install(&[file(&"0".repeat(64))], |_| {}).unwrap_err();
        assert_eq!(why, "The downloaded file model.onnx is not the expected one. Try again.");
        assert_eq!(fs::read_dir(dir.join("m")).unwrap().count(), 0, "nothing is left behind");

        let mut seen = Vec::new();
        install(&[file(right)], |p| seen.push(p)).unwrap();
        assert_eq!(fs::read(dir.join("m/model.onnx")).unwrap(), b"hello");
        assert_eq!(seen.last(), Some(&1.0));

        // It is here, so the source is not needed again.
        fs::remove_file(dir.join("from")).unwrap();
        install(&[file(right)], |_| {}).unwrap();
        // A damaged copy is not trusted, and a source that is gone is said plainly.
        fs::write(dir.join("m/model.onnx"), b"jello").unwrap();
        let why = install(&[file(right)], |_| {}).unwrap_err();
        assert!(why.starts_with("The download stopped."), "{why}");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_download_that_broke_off_goes_on_where_it_stopped() {
        let dir = scratch("goes-on");
        fs::create_dir_all(dir.join("m")).unwrap();
        let (from, part) = (dir.join("from"), dir.join("m/model.onnx.part"));
        let file = File {
            url: format!("file://{}", from.display()),
            path: dir.join("m/model.onnx"),
            bytes: 5,
            sha256: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824".into(),
        };
        // The line is cut after two bytes.
        fs::write(&from, b"he").unwrap();
        assert!(install(std::slice::from_ref(&file), |_| {}).is_err());
        assert_eq!(fs::read(&part).unwrap(), b"he", "what came is kept");
        // Only the rest is fetched: were the beginning fetched again, it would be the wrong file.
        fs::write(&from, b"XXllo").unwrap();
        let mut seen = Vec::new();
        install(std::slice::from_ref(&file), |p| seen.push(p)).unwrap();
        assert_eq!(fs::read(&file.path).unwrap(), b"hello");
        assert!(seen.first() >= Some(&0.4) && !part.exists(), "{seen:?}");
        // Whole, and only stopped before it could be checked: nobody fetches it again.
        fs::remove_file(&file.path).unwrap();
        fs::write(&part, b"hello").unwrap();
        install(std::slice::from_ref(&file), |_| {}).unwrap();
        // Whoever sends more than the file is long is stopped right there.
        fs::remove_file(&file.path).unwrap();
        fs::write(&from, b"hello, and so much more").unwrap();
        assert!(install(std::slice::from_ref(&file), |_| {}).is_err());
        assert_eq!(fs::read(&part).unwrap(), b"hello,");
        fs::write(&file.path, b"").unwrap();
        // One that is too long, or as long as it should be and wrong, starts over.
        for (wrong, tries) in [(&b"hello, you"[..], 1), (b"jello", 2), (b"je", 2)] {
            fs::remove_file(&file.path).unwrap();
            fs::write(&from, b"hello").unwrap();
            fs::write(&part, wrong).unwrap();
            let went = (1..=2).find(|_| install(std::slice::from_ref(&file), |_| {}).is_ok());
            assert_eq!(went, Some(tries), "{}", String::from_utf8_lossy(wrong));
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn it_says_100_only_when_all_of_it_is_here() {
        assert_eq!([0.0, 0.29, 0.99995, 1.0 - 1e-8, 1.0].map(percent), [0, 29, 99, 99, 100]);
    }

    #[test]
    fn what_would_not_fit_is_not_even_begun() {
        let dir = scratch("room");
        fs::create_dir_all(&dir).unwrap();
        let file = File { url: String::new(), path: dir.join("model.onnx"), bytes: 500, sha256: String::new() };
        let files = std::slice::from_ref(&file);
        assert!(fits(files, 100, SPARE + 600).is_ok());
        assert_eq!(fits(files, 100, SPARE + 599), Err(NO_ROOM.into()));
        fs::write(file.part(), [0; 200]).unwrap();
        assert!(fits(files, 100, SPARE + 400).is_ok(), "what came before it broke off takes no room again");
        assert!((1..u64::MAX).contains(&room(&dir)), "this computer says how much is free");
        assert_eq!(room(Path::new("/nowhere/at/all")), u64::MAX);
        let _ = fs::remove_dir_all(&dir);
    }
}
