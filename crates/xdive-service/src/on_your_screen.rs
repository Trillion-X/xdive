//! What is on the screen is still there after the service ended and started again: the lines, the notes and stickers, the layers,
//! what joins two things, what was said about one, and your own pens. Each has its own file in `on-your-screen`, written soon after
//! it changed.

use crate::app_status::parse_iso_timestamp;
use crate::harness_attach::atomic_write_text;
use crate::state::{now_unix_ms, ServiceState};
use serde::de::DeserializeOwned;
use serde::{Serialize, Serializer};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::ops::{Deref, DerefMut};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::Duration;
use std::{fs, io};

const SOON: Duration = Duration::from_millis(500);
const A_DAY: f64 = 86_400.0;

/// A value that knows whether somebody changed it since it was last written.
#[derive(Debug, Default)]
pub struct Kept<T> {
    value: T,
    changed: bool,
}

impl<T> From<T> for Kept<T> {
    fn from(value: T) -> Self {
        Self { value, changed: false }
    }
}

impl<T> Deref for Kept<T> {
    type Target = T;
    fn deref(&self) -> &T {
        &self.value
    }
}

impl<T> DerefMut for Kept<T> {
    fn deref_mut(&mut self) -> &mut T {
        self.changed = true;
        &mut self.value
    }
}

impl<T: Serialize> Serialize for Kept<T> {
    fn serialize<S: Serializer>(&self, to: S) -> Result<S::Ok, S::Error> {
        self.value.serialize(to)
    }
}

impl Kept<Vec<Value>> {
    /// The newest one of each id. True: there was none yet.
    pub fn put(&mut self, row: Value) -> bool {
        let old = self.value.iter().position(|one| one["id"] == row["id"]);
        match old {
            Some(n) => self[n] = row,
            None => self.push(row),
        }
        old.is_none()
    }
}

/// `Kept` whatever it holds.
pub(crate) trait Keep {
    /// A failed write needs the latest value even if nobody has changed it since.
    fn news(&mut self, retry: bool) -> Option<String>;
    fn bring_back(&mut self, was: &str) -> serde_json::Result<()>;
}

impl<T: Serialize + DeserializeOwned> Keep for Kept<T> {
    fn news(&mut self, retry: bool) -> Option<String> {
        if !self.changed && !retry {
            return None;
        }
        let text = serde_json::to_string(&self.value).ok()?;
        self.changed = false;
        Some(text)
    }

    fn bring_back(&mut self, was: &str) -> serde_json::Result<()> {
        self.value = serde_json::from_str(was)?;
        Ok(())
    }
}

/// Writes what changes, until it is told to end.
pub(crate) struct Keeper {
    ends: Arc<AtomicBool>,
    thread: JoinHandle<()>,
}

impl Keeper {
    /// What was there when the service last ended is back before this returns.
    pub fn start(state: Arc<ServiceState>) -> io::Result<Self> {
        let folder = state.data_dir_resolved().join("on-your-screen");
        state.each_kept(&mut |name, part| read(&folder, name, part));
        state.forget_what_is_over(now_unix_ms() as f64 / 1000.0);
        let ends = Arc::new(AtomicBool::new(false));
        let is_over = Arc::clone(&ends);
        let mut failed = HashSet::new();
        let thread = thread::Builder::new().name("xdive-on-your-screen".into()).spawn(move || loop {
            thread::park_timeout(SOON);
            let is_last = is_over.load(Ordering::Acquire);
            let mut news = Vec::new();
            state.each_kept(&mut |name, part| news.extend(part.news(failed.contains(name)).map(|text| (name, text))));
            for (name, text) in news {
                let path = folder.join(name).with_extension("json");
                if let Err(e) = atomic_write_text(&path, &text, 0o600) {
                    if failed.insert(name) {
                        eprintln!("xdive-service: {} was not written ({e})", path.display());
                    }
                } else {
                    failed.remove(name);
                }
            }
            if is_last {
                return;
            }
        })?;
        Ok(Self { ends, thread })
    }

    /// Returns when the last change is written.
    pub fn end(self) {
        self.ends.store(true, Ordering::Release);
        self.thread.thread().unpark();
        let _ = self.thread.join();
    }
}

fn read(folder: &Path, name: &str, part: &mut dyn Keep) {
    let path = folder.join(name).with_extension("json");
    let Ok(text) = fs::read_to_string(&path) else { return };
    if let Err(e) = part.bring_back(&text) {
        // It is put aside, not thrown away.
        eprintln!("xdive-service: {} can't be read ({e})", path.display());
        let _ = fs::rename(&path, path.with_extension("unreadable"));
    }
}

/// The lines without those that were taken off more than a day ago, so years of drawing stay a small file. Until then Undo and the
/// replay still find them.
pub(crate) fn forget_long_gone(lines: &mut Vec<Value>, now: f64) {
    let mut off: HashMap<String, f64> = HashMap::new();
    let mut sources = HashSet::new();
    for line in lines.iter() {
        let at = line["created_at"].as_str().and_then(parse_iso_timestamp).unwrap_or(now);
        for (what, on) in line["body"]["effects"].as_object().into_iter().flatten() {
            let names = names_in(on);
            match what.as_str() {
                "hide_refs" => names.into_iter().for_each(|name| {
                    off.entry(name).or_insert(at);
                }),
                "show_refs" => names.iter().for_each(|name| {
                    off.remove(name);
                }),
                "translate_by_ref" | "transform_by_ref" | "style_ref_by_ref" | "order_by_ref" => {}
                // Another line was made from it.
                _ => sources.extend(names),
            }
        }
    }
    let long_gone = |name: &String| !sources.contains(name) && off.get(name).is_some_and(|at| now - at > A_DAY);
    let mut there = HashSet::new();
    lines.retain(|line| {
        let Some((whole, paths)) = drawn(line) else { return true };
        let stays = !long_gone(&whole) && !paths.iter().all(long_gone);
        if stays {
            there.extend(paths);
            there.insert(whole);
        }
        stays
    });
    // What was only done to lines that are gone now.
    lines.retain(|line| drawn(line).is_some() || names_in(&line["body"]["effects"]).iter().any(|name| there.contains(name)));
}

/// The name of a whole mark and of each path in it, as `addressed-marks.ts` names them. `None`: nothing was drawn, something was only
/// done to other marks.
fn drawn(line: &Value) -> Option<(String, Vec<String>)> {
    let (id, body) = (line["id"].as_str()?, &line["body"]);
    let sets = ["coordinate_sets", "coordinateSets", "coordinate_set", "coordinateSet", "coordinates"]
        .iter().map(|key| &body[*key]).find(|value| !value.is_null());
    let sets = match sets {
        Some(Value::Array(rows)) => rows.as_slice(),
        Some(row) if row.is_object() => std::slice::from_ref(row),
        _ => &[],
    };
    if sets.is_empty() && !body["text"].is_object() && body.is_object() {
        return None;
    }
    let name = |(n, set): (usize, &Value)| set["refs"][0].as_str().map_or_else(|| format!("{id}:set:{n}"), String::from);
    Some((id.into(), if sets.is_empty() { vec![format!("{id}:set:0")] } else { sets.iter().enumerate().map(name).collect() }))
}

fn names_in(value: &Value) -> Vec<String> {
    match value {
        Value::String(name) => vec![name.clone()],
        Value::Array(rows) => rows.iter().flat_map(names_in).collect(),
        Value::Object(rows) => rows.iter().flat_map(|(name, on)| std::iter::once(name.clone()).chain(names_in(on))).collect(),
        _ => Vec::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::screen_items_ops::handle_post_marks;
    use crate::screen_safety_a11y::dispatch_safety_a11y_route;
    use crate::state::ServiceConfig;
    use serde_json::json;
    use std::path::PathBuf;

    fn folder(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("xdive-on-your-screen-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn service(dir: &Path) -> (Arc<ServiceState>, Keeper) {
        let config = ServiceConfig {
            socket_path: dir.join("c.sock"),
            auto_approve_rules_path: dir.join("auto-approve-rules.json"),
            enable_native_engines: false,
            ..Default::default()
        };
        let state = Arc::new(ServiceState::new(config));
        let keeper = Keeper::start(Arc::clone(&state)).unwrap();
        (state, keeper)
    }

    fn put(state: &ServiceState, item: Value) {
        state.put_placed_item(item.as_object().unwrap(), "").unwrap();
    }

    fn there(state: &ServiceState) -> Value {
        let now = state.http_state_snapshot();
        json!(["operations", "placed_items", "layers", "links", "comments_by_item", "styles", "tools", "sessions"].map(|part| now[part].clone()))
    }

    #[test]
    fn what_was_on_the_screen_is_there_after_a_restart() {
        let dir = folder("restart");
        let (state, keeper) = service(&dir);
        put(&state, json!({ "item_id": "note", "space": "screen", "kind": "note", "made_by": "Juno", "text": "Hi", "at": { "x": 40, "y": 60 } }));
        put(&state, json!({ "item_id": "star", "space": "screen", "kind": "sticker", "made_by": "actor:human", "payload": { "src": "data:image/png;base64,AA" } }));
        let line = json!({ "id": "line", "made_by": "actor:human", "created_at": "2026-12-22T16:36:22.615Z", "layer_path": "/workspace/plan",
            "body": { "coordinate_sets": [{ "points": [{ "values": [1, 2] }] }], "effects": {} } });
        assert_eq!(handle_post_marks(&state, line.to_string().as_bytes()).0, 200);
        state.create_link(json!({ "from_id": "note", "to_id": "star", "label": "then" }).as_object().unwrap()).unwrap();
        state.add_item_comment("note", json!({ "text": "Good", "made_by": "actor:human" }).as_object().unwrap()).unwrap();
        for (path, own) in [("/api/styles", "mine"), ("/api/tools", "star"), ("/api/sessions", "monday"), ("/api/styles", "mine")] {
            dispatch_safety_a11y_route(&state, "POST", path, &HashMap::new(), json!({ "id": own }).to_string().as_bytes()).unwrap();
        }
        let before = there(&state);
        assert_eq!(before[5].as_array().unwrap().len(), 1, "a pen that is saved again is one pen");
        assert!(before.as_array().unwrap().iter().all(|part| part.as_array().is_some_and(|rows| !rows.is_empty()) || part.as_object().is_some_and(|rows| !rows.is_empty())), "{before:#}");
        keeper.end();

        let (state, keeper) = service(&dir);
        assert_eq!(there(&state), before);
        state.remove_board_item("star");
        keeper.end();
        let (state, keeper) = service(&dir);
        assert_eq!(state.snapshot_placed_items().len(), 1, "what you take off stays off");
        keeper.end();
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn a_pen_layer_and_the_persons_edit_survive_a_restart() {
        let dir = folder("pen-layer");
        let (state, keeper) = service(&dir);
        let line = json!({"id":"ring","layer_path":"/workspace/pen/blue","made_by":"blue","maker_name":"Blue",
            "body":{"coordinate_sets":[{"points":[{"values":[90,100]},{"values":[110,100]}]}],"style":{"stroke":"#3478ea"}}});
        let edit = json!({"id":"change","made_by":"actor:human","body":{"coordinate_sets":[],
            "effects":{"edit_by_ref":{"ring:set:0":{"style":{"stroke":"#ff0000"}}}}}});
        for op in [&line, &edit] {
            assert_eq!(handle_post_marks(&state, op.to_string().as_bytes()).0, 200);
        }
        keeper.end();
        let (state, keeper) = service(&dir);
        let snapshot = state.http_state_snapshot();
        assert_eq!(snapshot["operations"][0]["body"], line["body"]);
        assert_eq!(snapshot["operations"][1]["body"], edit["body"]);
        let layer = snapshot["layers"].as_array().unwrap().iter().find(|l| l["path"] == line["layer_path"]).unwrap();
        assert_eq!(layer["made_by"], "blue");
        assert_eq!(layer["name"], "Blue");
        keeper.end();
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn every_way_the_page_reads_a_line_survives_a_restart() {
        let dir = folder("sets");
        let (state, keeper) = service(&dir);
        let set = json!({ "points": [{ "values": [1, 2] }] });
        for key in ["coordinate_sets", "coordinateSets", "coordinate_set", "coordinateSet", "coordinates"] {
            for sets in [json!([set]), set.clone()] {
                let line = json!({ "id": format!("{key}-{}", sets.is_array()), "made_by": "actor:human", "body": { (key): sets } });
                assert_eq!(handle_post_marks(&state, line.to_string().as_bytes()).0, 200);
            }
        }
        let before = state.http_state_snapshot()["operations"].clone();
        assert_eq!(before.as_array().unwrap().len(), 10);
        keeper.end();
        let (state, keeper) = service(&dir);
        assert_eq!(state.http_state_snapshot()["operations"], before);
        keeper.end();
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn a_failed_write_is_tried_again_even_at_the_end() {
        let dir = folder("retry");
        let (state, keeper) = service(&dir);
        let lines = dir.join("on-your-screen/lines.json");
        let items = dir.join("on-your-screen/items.json");
        for x in [1, 2, 3] {
            fs::create_dir_all(&lines).unwrap();
            let line = json!({ "id": "line", "made_by": "actor:human", "body": { "coordinate_sets": [{ "points": [{ "values": [x, 2] }] }] } });
            assert_eq!(handle_post_marks(&state, line.to_string().as_bytes()).0, 200);
            // Items are written after lines, so we know the write has already failed.
            put(&state, json!({ "item_id": format!("note-{x}"), "space": "screen", "kind": "note", "made_by": "Juno", "text": "Hi" }));
            wait_for(&items);
            fs::remove_file(&items).unwrap();
            if x == 1 {
                continue; // The line changes while the disk is still refusing it.
            }
            fs::remove_dir(&lines).unwrap();
            if x == 2 {
                wait_for(&lines);
                let saved: Value = serde_json::from_str(&fs::read_to_string(&lines).unwrap()).unwrap();
                assert_eq!(saved, state.http_state_snapshot()["operations"]);
                fs::remove_file(&lines).unwrap();
            }
        }
        keeper.end();
        let saved: Value = serde_json::from_str(&fs::read_to_string(lines).unwrap()).unwrap();
        assert_eq!(saved, state.http_state_snapshot()["operations"]);
        let _ = fs::remove_dir_all(dir);
    }

    fn wait_for(path: &Path) {
        for _ in 0..200 {
            if path.exists() {
                return;
            }
            thread::sleep(Duration::from_millis(50));
        }
        panic!("{} was never written", path.display());
    }

    #[test]
    fn it_is_written_soon_after_it_changed_and_only_then() {
        let dir = folder("soon");
        let (state, keeper) = service(&dir);
        thread::sleep(SOON * 2);
        assert!(!dir.join("on-your-screen").exists(), "nothing changed");
        put(&state, json!({ "item_id": "note", "space": "screen", "kind": "note", "made_by": "Juno", "text": "Hi" }));
        let path = dir.join("on-your-screen/items.json");
        wait_for(&path);
        assert!(fs::read_to_string(&path).unwrap().contains("\"note\""), "without waiting for the end");
        keeper.end();
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn what_goes_with_the_moment_does_not_come_back() {
        let dir = folder("moment");
        let (state, keeper) = service(&dir);
        put(&state, json!({ "item_id": "note", "space": "screen", "kind": "note", "made_by": "Juno", "text": "Hi" }));
        put(&state, json!({ "item_id": "ask", "space": "screen", "kind": "decision", "made_by": "Juno", "payload": { "title": "Go?", "choices": ["Yes", "No"] } }));
        put(&state, json!({ "item_id": "friend", "space": "screen", "kind": "note", "made_by": "guest", "persistence": "ephemeral" }));
        state.upsert_board_item(json!({ "id": "caption:1", "item_id": "caption:1", "kind": "voice-line", "made_by": "Juno" }));
        assert_eq!(state.snapshot_placed_items().len(), 4);
        keeper.end();
        let (state, keeper) = service(&dir);
        let left: Vec<Value> = state.snapshot_placed_items().iter().map(|item| item["item_id"].clone()).collect();
        assert_eq!(left, [json!("note")]);
        keeper.end();
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn a_line_that_is_sent_again_is_one_line() {
        let dir = folder("again");
        let (state, keeper) = service(&dir);
        for x in [1, 1, 2] {
            let line = json!({ "id": "line", "made_by": "actor:human", "body": { "coordinate_sets": [{ "points": [{ "values": [x, 2] }] }], "effects": {} } });
            handle_post_marks(&state, line.to_string().as_bytes());
        }
        let lines = state.http_state_snapshot()["operations"].clone();
        assert_eq!(lines.as_array().unwrap().len(), 1);
        assert_eq!(lines[0]["body"]["coordinate_sets"][0]["points"][0]["values"][0], 2, "the newest counts");
        keeper.end();
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn a_file_nobody_can_read_is_put_aside() {
        let dir = folder("broken");
        fs::create_dir_all(dir.join("on-your-screen")).unwrap();
        fs::write(dir.join("on-your-screen/lines.json"), "[{\"id\":").unwrap();
        let (state, keeper) = service(&dir);
        assert!(state.http_state_snapshot()["operations"].as_array().unwrap().is_empty());
        assert!(dir.join("on-your-screen/lines.unreadable").exists());
        keeper.end();
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn lines_taken_off_long_ago_are_forgotten_and_nothing_else_is() {
        let day = |n: u32| format!("2026-12-{n:02}T12:00:00.000Z");
        let line = |id: &str, on: u32| json!({ "id": id, "created_at": day(on), "body": { "coordinate_sets": [{ "points": [{ "values": [1, 2] }] }], "effects": {} } });
        let done = |id: &str, on: u32, effects: Value| json!({ "id": id, "created_at": day(on), "body": { "coordinate_sets": [], "effects": effects } });
        let named = json!({ "id": "named", "created_at": day(1), "body": { "coordinate_sets": [{ "refs": ["a"] }, { "refs": ["b"] }], "effects": {} } });
        let words = json!({ "id": "words", "created_at": day(1), "body": { "text": { "content": "Hi" }, "effects": {} } });
        let old = json!({ "id": "from an AI", "kind": "circle", "center": [1, 2] });
        let mut lines = vec![
            line("stays", 1), line("long gone", 1), line("gone today", 1), line("came back", 1), line("copied", 1), named, words, old,
            done("moved", 2, json!({ "translate_by_ref": { "stays:set:0": [5, 5], "long gone:set:0": [5, 5] } })),
            done("moved what is gone", 2, json!({ "translate_by_ref": { "long gone:set:0": [5, 5] } })),
            done("copy", 2, json!({ "copy_ref_by_ref": { "copied:set:0": ["second"] } })),
            done("off", 3, json!({ "hide_refs": ["long gone", "came back:set:0", "copied:set:0", "a", "words:set:0"] })),
            done("on", 4, json!({ "show_refs": ["came back:set:0"] })),
            done("off again", 20, json!({ "hide_refs": ["gone today:set:0", "long gone"] })),
        ];
        forget_long_gone(&mut lines, parse_iso_timestamp("2026-12-20T18:00:00Z").unwrap());
        let left: Vec<&str> = lines.iter().map(|line| line["id"].as_str().unwrap()).collect();
        assert_eq!(left, ["stays", "gone today", "came back", "copied", "named", "from an AI", "moved", "copy", "off", "on", "off again"]);
    }
}
