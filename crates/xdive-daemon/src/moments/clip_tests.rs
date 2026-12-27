//! “Clip that” against a made-up xstage that answers as the real one does, with a video made here by ffmpeg.

use super::super::op;
use crate::state::{DaemonConfig, DaemonState};
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::sync::mpsc::Receiver;
use std::sync::Arc;
use std::time::{Duration, Instant};

const AN_AI: Option<&str> = Some("mcp_rust_1a_900501");

fn folder(tag: &str) -> PathBuf {
    let folder = std::env::temp_dir().join(format!("xdive-clip-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&folder);
    std::fs::create_dir_all(&folder).unwrap();
    folder
}

fn service(folder: &Path) -> Arc<DaemonState> {
    let config = DaemonConfig { socket_path: folder.join("c.sock"), auto_approve_rules_path: folder.join("auto-approve-rules.json"), enable_native_engines: false, ..DaemonConfig::default() };
    Arc::new(DaemonState::new(config))
}

/// Seconds with a beep a second, or nothing on a computer that has no ffmpeg to make it.
fn video(folder: &Path, ending: &str) -> Option<PathBuf> {
    video_of(folder, ending, "1280x720", 30)
}

fn video_of(folder: &Path, ending: &str, size: &str, seconds: u32) -> Option<PathBuf> {
    let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"].into_iter().find(|path| Path::new(path).is_file())?;
    let file = folder.join(format!("recording.{ending}"));
    let made = std::process::Command::new(ffmpeg)
        .args(["-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i"]).arg(format!("testsrc2=s={size}:r=30:d={seconds}")).args(["-f", "lavfi", "-i"])
        .arg(format!("aevalsrc=if(lt(mod(t\\,1)\\,0.05)\\,0.5*sin(2*PI*1000*t)\\,0):s=48000:d={seconds}"))
        .args(["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "60", "-c:a", "aac"]).arg(&file)
        .status().is_ok_and(|status| status.success());
    assert!(made, "ffmpeg made no video");
    Some(file)
}

/// A made-up xstage: each call gets `answer`, or nothing at all. Gives its address.
fn xstage(answer: Option<String>) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = format!("http://{}/api/clip", listener.local_addr().unwrap());
    std::thread::spawn(move || {
        let mut held = Vec::new();
        for mut stream in listener.incoming().flatten() {
            let mut bytes = [0; 4096];
            let read = stream.read(&mut bytes).unwrap_or(0);
            assert!(String::from_utf8_lossy(&bytes[..read]).starts_with("POST /api/clip "));
            match &answer {
                Some(answer) => {
                    let _ = write!(stream, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{answer}", answer.len());
                }
                // Never answers, and never hangs up.
                None => held.push(stream),
            }
        }
    });
    address
}

fn wrote(file: &Path) -> Option<String> {
    Some(json!({ "ok": true, "saved": true, "clip": { "id": "clip-1", "source_file": file } }).to_string())
}

fn set(folder: &Path, rows: Value) {
    std::fs::write(folder.join("clips.json"), rows.to_string()).unwrap();
}

fn call(state: &DaemonState, ask: Value, client: Option<&str>) -> Result<Value, String> {
    op(state, "moments_clip", ask.as_object().unwrap(), client).map_err(|why| why.message().to_string())
}

fn sent(heard: &Receiver<String>, kind: &str) -> Vec<Value> {
    heard.try_iter().filter_map(|text| serde_json::from_str::<Value>(&text).ok()).filter(|message| message["type"] == kind).collect()
}

fn kept_files(folder: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(folder.join("moments-files")).into_iter().flatten().flatten()
        .map(|entry| entry.path().extension().unwrap_or_default().to_string_lossy().into_owned()).collect();
    names.sort();
    names
}

#[test]
fn the_last_seconds_become_a_moment_of_theirs() {
    let folder = folder("made");
    let Some(recording) = video(&folder, "mp4") else { return println!("skipped: no ffmpeg") };
    let state = service(&folder);
    let (_, heard) = state.subscribe_ws();
    set(&folder, json!({ "address": xstage(wrote(&recording)) }));
    let began = Instant::now();
    let made = call(&state, json!({ "seconds": 7, "wait": true }), None).unwrap();
    println!("MEASURED clip: card can open {} ms after xstage was asked (the file is there at once)", began.elapsed().as_millis());
    assert!(began.elapsed() < Duration::from_secs(2));
    let step = &made["row"]["do"][0];
    assert!(step["play"].as_str().unwrap().starts_with("video:"), "{made}");
    assert!((6_900.0..=7_200.0).contains(&made["lasts"].as_f64().unwrap()), "{made}");
    let cut = json!({ "id": made["id"], "put": { "at": "do.0.with.cut", "value": [2000, 5000] } });
    let cut = op(&state, "moments_change", cut.as_object().unwrap(), None).map_err(|why| why.message().to_string()).unwrap();
    assert_eq!(cut["lasts"].as_f64(), Some(3000.0), "cut, it plays its part once and does not go round to fill the old time");
    assert!(made["row"]["name"].as_str().unwrap().starts_with("Clip, "), "{made}");
    assert_eq!(made["row"]["how"]["loud"], 1);
    let card = sent(&heard, "moment:clipped").remove(0);
    assert_eq!((&card["id"], &card["by_ai"]), (&made["id"], &json!(false)));
    assert_eq!(kept_files(&folder), ["mp4", "png", "wav"], "the video, its small picture and its sound, and nothing left over");
    assert!(recording.is_file(), "xstage's own file is left alone");
    let _ = std::fs::remove_dir_all(&folder);
}

/// What a person gets when they say it: the last thirty seconds, as big as a screen.
#[test]
fn thirty_seconds_of_a_whole_screen_are_there_in_two() {
    let folder = folder("whole");
    let Some(recording) = video_of(&folder, "mp4", "1920x1080", 40) else { return println!("skipped: no ffmpeg") };
    let state = service(&folder);
    set(&folder, json!({ "address": xstage(wrote(&recording)) }));
    let began = Instant::now();
    let made = call(&state, json!({ "wait": true }), None).unwrap();
    let took = began.elapsed();
    println!("MEASURED clip of thirty seconds, 1920 by 1080: {} ms", took.as_millis());
    assert!((29_900.0..=30_200.0).contains(&made["lasts"].as_f64().unwrap()), "{made}");
    assert!(took < Duration::from_secs(2), "{took:?}");
    let _ = std::fs::remove_dir_all(&folder);
}

/// Most people have no ffmpeg. Then the Mac's own tool cuts it.
#[test]
fn a_mac_without_ffmpeg_cuts_it_too() {
    let folder = folder("mac");
    let Some(recording) = video(&folder, "mp4") else { return println!("skipped: no ffmpeg") };
    let state = service(&folder);
    let rows: Value = serde_json::from_str(super::ROWS).unwrap();
    let own: Vec<&Value> = rows["tools"].as_array().unwrap().iter().filter(|tool| tool["program"] == "avconvert").collect();
    assert_eq!(own.len(), 1);
    set(&folder, json!({ "address": xstage(wrote(&recording)), "tools": own }));
    let began = Instant::now();
    let made = call(&state, json!({ "seconds": 7, "wait": true }), None).unwrap();
    println!("MEASURED clip, by the Mac's own tool: {} ms", began.elapsed().as_millis());
    // It begins on a whole frame that stands by itself, so it may be a little longer.
    assert!((6_900.0..=9_100.0).contains(&made["lasts"].as_f64().unwrap()), "{made}");
    assert_eq!(kept_files(&folder), ["mp4", "png", "wav"]);
    let _ = std::fs::remove_dir_all(&folder);
}

#[test]
fn an_ai_gets_the_row_and_can_cut_it() {
    let folder = folder("ai");
    let Some(recording) = video(&folder, "mkv") else { return println!("skipped: no ffmpeg") };
    let state = service(&folder);
    set(&folder, json!({ "address": xstage(wrote(&recording)) }));
    let said = call(&state, json!({ "seconds": 10, "name": "The save" }), AN_AI).unwrap();
    let words = said["words"].as_str().unwrap();
    assert!(words.contains("The save") && words.contains("do.0.with.cut") && words.contains("video:"), "{words}");
    let id = words.split("with id ").nth(1).unwrap().split('.').next().unwrap().to_string();
    let cut = json!({ "id": id, "put": { "at": "do.0.with.cut", "value": [2000, 5000] } });
    let changed = op(&state, "moments_change", cut.as_object().unwrap(), AN_AI).map_err(|why| why.message().to_string()).unwrap();
    assert!(changed["words"].as_str().unwrap().contains("0:02"), "{changed}");
    let _ = std::fs::remove_dir_all(&folder);
}

#[test]
fn what_goes_wrong_is_one_sentence_and_leaves_nothing() {
    let folder = folder("wrong");
    let state = service(&folder);
    let words = folder.join("words.mp4");
    std::fs::write(&words, "this is no video").unwrap();
    let nothing = json!({ "ok": true, "saved": false, "clip": { "source_file": null }, "words": "OBS holds no last seconds." }).to_string();
    let closed = format!("http://{}/api/clip", TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap());
    let mut cases = vec![
        (closed, "isn’t open"),
        (xstage(None), "didn’t answer"),
        (xstage(Some("<html>no".into())), "no video that can be played"),
        (xstage(Some(json!({ "ok": false }).to_string())), "no video that can be played"),
        (xstage(Some(nothing)), "Nothing is on air"),
        (xstage(wrote(&words)), "no video that can be played"),
        (xstage(wrote(Path::new("/nowhere/at/all.mp4"))), "no video that can be played"),
    ];
    let long = video(&folder, "mp4");
    if let Some(long) = &long {
        cases.push((xstage(wrote(long)), "which is no clip"));
    }
    for (address, why) in cases {
        set(&folder, json!({ "address": address, "answers_in_s": 1, "most_source_s": if why.contains("clip") { 10 } else { 900 } }));
        let began = Instant::now();
        let said = call(&state, json!({ "wait": true }), None).expect_err(why);
        assert!(said.contains(why), "{why}: {said}");
        assert!(began.elapsed() < Duration::from_secs(5), "{why} took {:?}", began.elapsed());
        assert!(kept_files(&folder).is_empty(), "{why} left {:?}", kept_files(&folder));
    }
    let _ = std::fs::remove_dir_all(&folder);
}

#[test]
fn a_moment_that_tells_clip_wanted_gets_one() {
    let folder = folder("told");
    let Some(recording) = video(&folder, "mp4") else { return println!("skipped: no ffmpeg") };
    let state = service(&folder);
    let (_, heard) = state.subscribe_ws();
    set(&folder, json!({ "address": xstage(wrote(&recording)) }));
    let shutdown = Arc::new(AtomicBool::new(false));
    super::super::start(&state, Arc::clone(&shutdown)).unwrap();
    let told = json!({ "event": { "on": "clip.wanted", "seconds": 5 } });
    op(&state, "moment:told", told.as_object().unwrap(), None).map_err(|why| why.message().to_string()).unwrap();
    let began = Instant::now();
    let card = loop {
        if let Some(card) = sent(&heard, "moment:clipped").pop() {
            break card;
        }
        assert!(began.elapsed() < Duration::from_secs(10), "no clip came");
        std::thread::sleep(Duration::from_millis(20));
    };
    assert!((4_900..=5_200).contains(&card["data"]["videos"].as_object().unwrap().values().next().unwrap()["ms"].as_u64().unwrap()), "{card}");
    // Nobody outside can say it: a program or an AI asks with moments_clip.
    let outside = op(&state, "moments_tell", told.as_object().unwrap(), AN_AI);
    assert!(outside.is_err(), "clip.wanted is not for telling");
    shutdown.store(true, std::sync::atomic::Ordering::Release);
    let _ = std::fs::remove_dir_all(&folder);
}
