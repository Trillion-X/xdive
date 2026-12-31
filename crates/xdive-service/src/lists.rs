//! The door to the person's lists (pins, order, groups), which `keep-lists-of-rows` keeps: which list a request means, who
//! is there, who asks, and who is told.
//!
//! The AIs of a room are one list and the view of all rooms is another, with an order of its own.
//!
//! There are three ways in, to the same lists, and each change is told in `lists:changed`:
//! - The app's screens ask on the control socket: `lists_show`, `lists_add`, `lists_also`, `lists_move`, `lists_name`, `lists_colour`,
//!   `lists_icon`, `lists_says`, `lists_place`, `lists_picture`, `lists_fold`, `lists_pin`, `lists_close`, `lists_group`, `lists_ungroup`, `lists_remove`, `lists_undo` and `lists_redo`. They go by
//!   row id or key, and get `{ ok, list, … }`.
//! - An AI that comes new goes into its group by itself (`arrive.rs`).
//! - An AI has one tool, `xdive_organize` (`organize.rs`). It goes by names and answers in words.

pub(crate) mod arrive;
mod organize;
pub(crate) use organize::organize;

use crate::state::{ServiceError, ServiceState};
use keep_lists_of_rows::{Ask, Changed, Lists};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::sync::TryLockError;

pub const CHANGED: &str = "lists:changed";
pub const GAP_DETECTED: &str = "lists:gap_detected";
const FILE: &str = "lists.sqlite";
/// The AIs of all rooms. A room's are `ais-<room>`.
const ALL: &str = "ais";

pub(crate) struct Open {
    lists: Lists,
    /// The `alias_stamp` at which each list's keys were last asked about: asking about every row each time is too slow.
    asked: HashMap<String, Option<(i64, i64)>>,
}

/// An AI that is there now, with its row as `list_actors` says it.
struct There {
    key: String,
    row: Value,
}

fn there(actors: &Value) -> Vec<There> {
    let mut seen = HashSet::new();
    actors.as_array().into_iter().flatten().filter_map(|row| {
        let key = format!("ai:{}", row["canonical_key"].as_str().or_else(|| row["id"].as_str())?);
        seen.insert(key.clone()).then(|| There { key, row: row.clone() })
    }).collect()
}

/// A list's id is also its Trillion row type: small letters, numbers and "-".
fn room_list(room: &str) -> String {
    let slug: String = room.chars().take(40).map(|c| if c.is_ascii_alphanumeric() { c.to_ascii_lowercase() } else { '-' }).collect();
    if slug == room {
        return format!("{ALL}-{slug}");
    }
    let hash = room.bytes().fold(0x811c_9dc5_u32, |hash, byte| (hash ^ u32::from(byte)).wrapping_mul(0x0100_0193));
    format!("{ALL}-{slug}-{hash:08x}")
}

/// The room the person's screen shows. While somebody shares a screen, the party's active room is the share's.
fn room_in_use(state: &ServiceState) -> String {
    state.surfaces_party().list_rooms().0
}

/// `list`, or `room` for one room's AIs, or `all` for the view of all rooms.
fn named_list(args: &Value) -> Option<String> {
    let text = |field: &str| args[field].as_str().map(str::trim).filter(|text| !text.is_empty());
    text("list").map(String::from).or_else(|| (args["all"] == true).then(|| ALL.to_string())).or_else(|| text("room").map(room_list))
}

/// The person is "You" unless their screen gives a name. An AI is always who its connection says.
pub(crate) fn who(state: &ServiceState, client: Option<&str>, args: &Value) -> String {
    if !client.is_some() {
        return args["by"].as_str().map(str::trim).filter(|by| !by.is_empty()).unwrap_or("You").to_string();
    }
    let known = client.and_then(|client| state.chats().key_of(client)).and_then(|key| state.identities().get_identity(&key));
    known.map_or_else(|| "An AI".to_string(), |who| who.call_name)
}

/// What an AI's steps and tours are found by: its chat's lasting key, which a new name doesn't change.
pub(crate) fn whose(state: &ServiceState, client: Option<&str>) -> String {
    match client.filter(|_| client.is_some()) {
        Some(client) => state.chats().key_of(client).unwrap_or_else(|| client.to_string()),
        None => "person".to_string(),
    }
}

/// The lists, opened the first time they are wanted.
fn opened<'a>(state: &ServiceState, held: &'a mut Option<Open>) -> Result<&'a mut Open, ServiceError> {
    if held.is_none() {
        let lists = Lists::open(&state.data_dir_resolved().join(FILE)).map_err(ServiceError::Internal)?;
        if let Some(problem) = lists.problem() {
            eprintln!("xdive-service: {problem}");
        }
        *held = Some(Open { lists, asked: HashMap::new() });
    }
    held.as_mut().ok_or_else(|| ServiceError::Internal("The lists aren't open.".to_string()))
}

/// The key an AI goes by now, when two chats have turned out to be one.
fn same_ai(state: &ServiceState) -> impl Fn(&str) -> Option<String> + '_ {
    |key| {
        let now = state.identities().resolve_alias(key.strip_prefix("ai:")?)?;
        Some(format!("ai:{now}")).filter(|now| now != key)
    }
}

/// `same_ai` for these and nobody else. However many they are, the store is asked once.
fn same_of<'a>(state: &ServiceState, keys: impl IntoIterator<Item = &'a str>) -> impl Fn(&str) -> Option<String> {
    let now = state.identities().keys_of(keys.into_iter().filter_map(|key| key.strip_prefix("ai:")));
    move |key| Some(format!("ai:{}", now.get(key.strip_prefix("ai:")?)?)).filter(|now| now != key)
}

/// The lists, after the rows of this one followed their AIs.
fn kept_up<'a>(state: &ServiceState, held: &'a mut Option<Open>, id: &str) -> Result<&'a mut Lists, ServiceError> {
    let Open { lists, asked } = opened(state, held)?;
    let stamp = state.identities().alias_stamp();
    if stamp.is_none() || asked.get(id) != Some(&stamp) {
        tell(state, &lists.rekey(Some(id), &same_ai(state)).map_err(ServiceError::Internal)?);
        asked.insert(id.to_string(), stamp);
    }
    Ok(lists)
}

fn tell(state: &ServiceState, changed: &Changed) {
    if !changed.is_empty() {
        let mut message = changed.json();
        message["type"] = json!(CHANGED);
        state.broadcast_ws(&message);
    }
}

impl ServiceState {
    /// The lasting keys of the AIs they pinned. None while somebody changes a list: they ask who is here themselves, so nobody waits for them.
    pub(crate) fn pinned_in_lists(&self) -> Option<Vec<String>> {
        let mut held = match self.lists.try_lock() {
            Ok(held) => held,
            Err(TryLockError::Poisoned(e)) => e.into_inner(),
            Err(TryLockError::WouldBlock) => return None,
        };
        // Who asks for pins is no reason to make the file.
        if held.is_none() && !self.data_dir_resolved().join(FILE).exists() {
            return Some(Vec::new());
        }
        let open = opened(self, &mut held).ok()?;
        let keys: Vec<&str> = open.lists.pinned().into_iter().filter_map(|key| key.strip_prefix("ai:")).collect();
        let now = self.identities().keys_of(&keys);
        Some(keys.into_iter().map(|key| now.get(key).map_or(key, String::as_str).to_string()).collect())
    }

    /// Whoever the person takes out is no longer pinned in any list. Says whether anybody was. Nobody who holds `inner` may ask.
    pub(crate) fn unpin(&self, is_out: impl Fn(&str) -> bool) -> bool {
        let mut held = self.lists.lock().unwrap_or_else(|e| e.into_inner());
        if held.is_none() && !self.data_dir_resolved().join(FILE).exists() {
            return false;
        }
        let Ok(open) = opened(self, &mut held) else { return false };
        let same = same_ai(self);
        let (by, whose) = (who(self, None, &Value::Null), whose(self, None));
        let mut was_pinned = false;
        for list in open.lists.lists() {
            let id = list["id"].as_str().unwrap_or_default();
            // A list nobody opened since may still have the name the chat had before.
            let is_gone = |key: &str| is_out(key) || self.identities().resolve_alias(key).is_some_and(|now| is_out(&now));
            let is_its = |row: &Value| row["pinned"] == true && row["key"].as_str().and_then(|key| key.strip_prefix("ai:")).is_some_and(is_gone);
            let rows: Vec<Value> = open.lists.show(id, &[], &same).into_iter().filter(is_its).map(|row| row["id"].clone()).collect();
            if rows.is_empty() {
                continue;
            }
            let ask = Ask { list: id, by: &by, whose: &whose, present: &[], same: &same, label: "AIs", room: list["room"].as_str() };
            match open.lists.change("pin", &json!({ "rows": rows, "pinned": false }), &ask) {
                Ok(changed) => tell(self, &changed),
                Err(problem) => eprintln!("xdive-service: somebody who was taken out stays pinned: {problem}"),
            }
            was_pinned = true;
        }
        was_pinned
    }

    /// A chat that had only a seat told its name, or somebody took the place of one that rests: their places go along. No alias says so, so
    /// the key they had does.
    pub(crate) fn lists_follow(&self, before: &str, key: &str) {
        let (was, now) = (format!("ai:{before}"), format!("ai:{key}"));
        let mut held = self.lists.lock().unwrap_or_else(|e| e.into_inner());
        // A chat that names itself is no reason to make the file.
        if held.is_none() && !self.data_dir_resolved().join(FILE).exists() {
            return;
        }
        let follow = |lists: &mut Lists| lists.rekey(None, &|other| (other == was).then(|| now.clone())).map_err(ServiceError::Internal);
        match opened(self, &mut held).and_then(|open| follow(&mut open.lists)) {
            Ok(changed) => tell(self, &changed),
            Err(problem) => eprintln!("xdive-service: the lists didn't follow {before}: {}", problem.message()),
        }
    }
}

pub(crate) fn op(state: &ServiceState, op: &str, req: &Map<String, Value>, client: Option<&str>) -> Result<Value, ServiceError> {
    let verb = op.trim_start_matches("lists_");
    let args = Value::Object(req.clone());
    let named = named_list(&args);
    let id = named.clone().unwrap_or_else(|| room_list(&room_in_use(state)));
    let of_ais = id == ALL || id.starts_with("ais-");
    let by = who(state, client, &args);
    let whose = whose(state, client);
    let actors = if of_ais { state.list_actors(None)["actors"].take() } else { Value::Null };
    let present_now = there(&actors);

    let mut held = state.lists.lock().unwrap_or_else(|e| e.into_inner());
    let lists = kept_up(state, &mut held, &id)?;
    let same = same_ai(state);

    let head = lists.lists().into_iter().find(|list| list["id"] == id.as_str());
    let room = Some(&id).filter(|id| of_ais && *id != ALL).and_then(|id| {
        let said = args["room"].as_str().map(str::to_string);
        said.or_else(|| head.as_ref()?["room"].as_str().map(str::to_string)).or_else(|| id.strip_prefix("ais-").map(str::to_string))
    });
    let in_this_list = |there: &There| room.as_deref().is_none_or(|room| there.row["room_id"] == room);
    let present: Vec<String> = match args["present"].as_array() {
        Some(keys) => keys.iter().filter_map(|key| key.as_str().map(String::from)).collect(),
        None if of_ais => present_now.iter().filter(|there| in_this_list(there)).map(|there| there.key.clone()).collect(),
        None => Vec::new(),
    };
    let label = if of_ais { "AIs" } else { id.as_str() };

    let changed = match verb {
        "show" => {
            let mut rows = lists.show(&id, &present, &same);
            for row in rows.iter_mut().filter(|row| row["key"].as_str().is_some_and(|key| key.starts_with("ai:"))) {
                let found = present_now.iter().find(|there| row["key"] == there.key.as_str());
                row["away"] = json!(!found.is_some_and(in_this_list));
                if let Some(there) = found {
                    (row["actor"], row["called"], row["room"]) = (there.row["id"].clone(), there.row["name"].clone(), there.row["room_id"].clone());
                }
            }
            let list = head.unwrap_or_else(|| json!({ "id": id, "label": label, "room": room }));
            let open_gap_count = arrive::read_gaps(state).iter().filter(|gap| gap.status == "open" && gap.list == id).count();
            let unsorted_group_id = arrive::find_unsorted_folder_for_list(state, &id, &rows).map(|(uid, _)| uid);
            return Ok(json!({
                "ok": true,
                "list": list,
                "rows": rows,
                "lists": lists.lists(),
                "steps": lists.steps(),
                "problem": lists.problem(),
                "open_gap_count": open_gap_count,
                "unsorted_group_id": unsorted_group_id,
                "sorting_on": arrive::is_sorting_on(state),
            }));
        }
        "undo" => lists.undo(args["step"].as_i64(), named.as_deref(), &by),
        "redo" => args["step"].as_i64().ok_or_else(|| "Say which step.".to_string()).and_then(|step| lists.redo(step, &by)),
        // A whole list goes only when it is named: an empty call must not clear the room in use.
        "remove" if named.is_none() && args.get("rows").or_else(|| args.get("row")).is_none() => {
            return Err(ServiceError::BadRequest("Say which rows, or name the list to remove.".to_string()));
        }
        _ => {
            let ask = Ask { list: &id, by: &by, whose: &whose, present: &present, same: &same, label, room: room.as_deref() };
            lists.change(verb, &args, &ask)
        }
    }
    .map_err(ServiceError::BadRequest)?;
    // Under the lock, so that the messages come in the order of the steps.
    tell(state, &changed);
    // A step from before two names became one brings the old name back.
    if verb == "undo" || verb == "redo" {
        tell(state, &lists.rekey(None, &same).map_err(ServiceError::Internal)?);
    }
    let unsorted_after: Vec<(String, Option<String>)> = if (verb == "undo" || verb == "redo") && changed.whose == arrive::WHOSE {
        let touched_lists: std::collections::BTreeSet<String> = changed.touched_keys.iter().map(|(list, _)| list.clone()).collect();
        touched_lists
            .into_iter()
            .map(|list_id| {
                let rows = lists.show(&list_id, &[], &same);
                let uid = arrive::find_unsorted_folder_for_list(state, &list_id, &rows).map(|(uid, _)| uid);
                (list_id, uid)
            })
            .collect()
    } else {
        Vec::new()
    };
    drop(held);
    if !unsorted_after.is_empty() {
        if verb == "undo" {
            arrive::on_sort_undone(state, &changed.touched_keys, &unsorted_after);
        } else {
            arrive::on_sort_redone(state, &changed.touched_keys, &changed.rows, &unsorted_after);
        }
    }
    let mut reply = changed.json();
    reply["ok"] = json!(true);
    reply["list"] = json!(id);
    reply["made"] = json!(changed.made);
    Ok(reply)
}

/// Read-only view of open BLAKE3 (`1f:<hex>`) content-identity domain gaps (zero plaintext titles) and the “Not sorted yet” group id.
pub(crate) fn gaps(state: &ServiceState, req: &Map<String, Value>) -> Result<Value, ServiceError> {
    let args = Value::Object(req.clone());
    let id = named_list(&args).unwrap_or_else(|| room_list(&room_in_use(state)));
    let open_gaps: Vec<arrive::GapRecord> = arrive::read_gaps(state)
        .into_iter()
        .filter(|gap| gap.status == "open" && gap.list == id)
        .collect();
    let unsorted_group_id = {
        let mut held = state.lists.lock().unwrap_or_else(|e| e.into_inner());
        if held.is_none() && !state.data_dir_resolved().join(FILE).exists() {
            None
        } else {
            opened(state, &mut held)
                .ok()
                .and_then(|open| arrive::find_unsorted_folder_for_list(state, &id, &open.lists.show(&id, &[], &|_| None)))
                .map(|(uid, _)| uid)
        }
    };
    Ok(json!({
        "ok": true,
        "list": id,
        "open_count": open_gaps.len(),
        "unsorted_group_id": unsorted_group_id,
        "gaps": open_gaps,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::ServiceConfig;
    use std::path::{Path, PathBuf};

    pub(super) fn folder(name: &str) -> PathBuf {
        let folder = std::env::temp_dir().join(format!("xdive-lists-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        std::fs::create_dir_all(&folder).unwrap();
        folder
    }

    pub(super) fn start(folder: &Path) -> ServiceState {
        let mut config = ServiceConfig::default();
        config.enable_native_engines = false;
        config.auto_approve_rules_path = folder.join("auto-approve-rules.json");
        ServiceState::new(config)
    }

    fn call(state: &ServiceState, op: &str, client: Option<&str>, args: Value) -> Value {
        crate::socket::dispatch_op(state, op, args.as_object().unwrap(), client, None).unwrap_or_else(|e| panic!("{op}: {}", e.message()))
    }

    pub(super) fn peer(state: &ServiceState, name: &str, room: &str) -> String {
        let spawned = state.spawn_peer(json!({ "harness_kind": "turn", "name": name, "room_id": room }).as_object().unwrap()).unwrap();
        format!("ai:{}", spawned["peer"]["id"].as_str().unwrap())
    }

    /// The rows of these AIs and the groups, as they read.
    fn reads(state: &ServiceState, place: Value, ours: &[&String]) -> Vec<String> {
        call(state, "lists_show", None, place)["rows"].as_array().unwrap().iter().filter(|row| {
            row["key"].as_str().is_none_or(|key| ours.iter().any(|ours| *ours == key))
        }).map(|row| {
            let name = row["name"].as_str().or_else(|| row["called"].as_str()).unwrap_or_else(|| row["key"].as_str().unwrap_or("group"));
            format!("{}{name}", "  ".repeat(row["depth"].as_u64().unwrap() as usize))
        }).collect()
    }

    #[test]
    fn the_same_ai_can_be_shown_in_several_groups() {
        let folder = folder("also");
        let state = start(&folder);
        let ann = peer(&state, "Ann", "main");
        let bo = peer(&state, "Bo", "main");
        let made = call(&state, "lists_group", None, json!({"groups":[
            {"name":"Media","rows":[ann,bo]}, {"name":"Books","rows":[ann]}
        ]}));
        let third = call(&state, "lists_add", None, json!({"name":"Ethös"}))["made"][0].clone();
        let before = call(&state, "lists_show", None, json!({}))["rows"].clone();
        let done = call(&state, "lists_also", None, json!({"rows":[ann,bo],"into":third}));
        assert_eq!(done["says"], "You put 2 AIs also into “Ethös”");
        assert_eq!(reads(&state, json!({}), &[&ann,&bo]), ["Media","  Ann","  Bo","Books","  Ann","Ethös","  Ann","  Bo"]);
        let shown = call(&state, "lists_show", None, json!({}));
        let places: Vec<_> = shown["rows"].as_array().unwrap().iter().filter(|row| row["key"] == ann).collect();
        assert!(places[0].get("also").is_none());
        assert!(places[1..].iter().all(|row| row["also"] == true && row["called"] == "Ann" && row["away"] == false));
        let bad = json!({"rows":[made["made"][0]],"into":third});
        assert_eq!(crate::socket::dispatch_op(&state, "lists_also", bad.as_object().unwrap(), None, None).unwrap_err().message(), "A group can only be in one place.");
        call(&state, "lists_undo", None, json!({"step":done["step"]}));
        assert_eq!(call(&state, "lists_show", None, json!({}))["rows"], before);
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_shared_screen_doesnt_move_the_list_to_an_empty_room() {
        let folder = folder("share");
        let state = start(&folder);
        let ann = peer(&state, "Ann", "main");
        state.surfaces_party().shares_in("room_d44e634ed3ee");
        assert_eq!(state.surfaces_party().active_room_id(), "main", "a share is not the room the person is in");
        call(&state, "lists_group", None, json!({ "rows": [ann], "name": "Writers" }));
        assert_eq!(reads(&state, json!({ "room": "main" }), &[&ann]), ["Writers", "  Ann"]);
        let words = organize(&state, &Map::new(), Some("mcp_0")).unwrap();
        assert!(words.as_str().unwrap().starts_with("The AIs in Main, top first:\nGroup “Writers”:\n  Ann"), "{words}");
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn two_rooms_arranged_by_hand_are_still_so_after_a_restart() {
        let folder = folder("rooms");
        let state = start(&folder);
        let (ann, bo, cy) = (peer(&state, "Ann", "studio"), peer(&state, "Bo", "studio"), peer(&state, "Cy", "Back Room"));
        let ours = [&ann, &bo, &cy];
        call(&state, "lists_move", None, json!({ "room": "studio", "row": bo, "before": ann }));
        call(&state, "lists_group", None, json!({ "room": "Back Room", "rows": [cy], "name": "Writers" }));
        call(&state, "lists_group", None, json!({ "all": true, "rows": [cy, ann], "name": "Mine", "colour": "#f80" }));
        let check = |state: &ServiceState| {
            assert_eq!(reads(state, json!({ "room": "studio" }), &ours), ["Bo", "Ann"]);
            assert_eq!(reads(state, json!({ "room": "Back Room" }), &ours), ["Writers", "  Cy"]);
            // The group is where the first one named was, so Bo, who was above it, stays above it.
            assert_eq!(reads(state, json!({ "all": true }), &ours), ["Bo", "Mine", "  Cy", "  Ann"]);
        };
        check(&state);
        let all = call(&state, "lists_show", None, json!({ "all": true }));
        let room = |key: &str| all["rows"].as_array().unwrap().iter().find(|row| row["key"] == key).unwrap()["room"].clone();
        assert_eq!((room(&ann), room(&cy)), (json!("studio"), json!("Back Room")));
        drop(state);

        let state = start(&folder);
        check(&state);
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn an_ai_arranges_them_and_one_undo_brings_the_old_order_back() {
        let folder = folder("arrange");
        let state = start(&folder);
        let keys: Vec<String> = ["Ann", "Bo", "Cy", "Dee"].iter().map(|name| peer(&state, name, "main")).collect();
        let ours: Vec<&String> = keys.iter().collect();
        state.register_present("mcp_7", json!({ "name": "Ada" }).as_object().unwrap()).unwrap();
        let before = reads(&state, json!({}), &ours);
        let (_, heard) = state.subscribe_ws();
        let told = || heard.try_iter().filter_map(|m| serde_json::from_str::<Value>(&m).ok()).filter(|m| m["type"] == CHANGED).collect::<Vec<_>>();

        let groups = json!({ "groups": [{ "rows": [keys[0], keys[2]], "name": "One" }, { "rows": [keys[1], keys[3]], "name": "Two" }] });
        let done = call(&state, "lists_group", Some("mcp_7"), groups);
        assert_eq!(done["says"], "Ada put 4 AIs into 2 groups");
        assert_eq!(reads(&state, json!({}), &ours), ["One", "  Ann", "  Cy", "Two", "  Bo", "  Dee"]);
        let messages = told();
        assert_eq!(messages.len(), 1);
        assert_eq!((&messages[0]["by"], &messages[0]["step"]), (&json!("Ada"), &done["step"]));

        // One change, one row in the message. No change, no message.
        call(&state, "lists_colour", None, json!({ "row": keys[0], "colour": "#0cf" }));
        assert_eq!(told()[0]["rows"].as_array().unwrap().len(), 1);
        call(&state, "lists_colour", None, json!({ "row": keys[0], "colour": "#0cf" }));
        assert!(told().is_empty());

        let empty = crate::socket::dispatch_op(&state, "lists_remove", &Map::new(), None, None);
        assert_eq!(empty.unwrap_err().message(), "Say which rows, or name the list to remove.");
        // An AI takes back nothing here, and takes nobody out: not a row, not the whole list.
        for (op, ask) in [("lists_undo", json!({ "step": done["step"] })), ("lists_redo", json!({ "step": done["step"] })), ("lists_remove", json!({ "row": keys[0] })), ("lists_remove", json!({ "list": "ais" }))] {
            let refused = crate::socket::dispatch_op(&state, op, ask.as_object().unwrap(), Some("mcp_7"), None);
            assert!(matches!(refused, Err(ServiceError::Forbidden(_))), "{op}");
        }

        call(&state, "lists_undo", None, json!({ "step": done["step"] }));
        assert_eq!(reads(&state, json!({}), &ours), before);
        assert_eq!(told()[0]["says"], "You undid: Ada put 4 AIs into 2 groups");
        let shown = call(&state, "lists_show", None, json!({}));
        assert_eq!(shown["rows"].as_array().unwrap().iter().find(|row| row["key"] == keys[0].as_str()).unwrap()["colour"], "#0cf");

        // Done again it is the same step, told like the first time.
        let again = call(&state, "lists_redo", None, json!({ "step": done["step"] }));
        assert_eq!((&again["step"], &again["says"]), (&done["step"], &done["says"]));
        assert_eq!(reads(&state, json!({}), &ours), ["One", "  Ann", "  Cy", "Two", "  Bo", "  Dee"]);
        assert_eq!(told()[0]["step"], done["step"]);
        let _ = std::fs::remove_dir_all(folder);
    }

    /// What a move costs here, on top of the library: who is there, and asking identity about every AI in the list.
    #[test]
    fn a_move_in_a_long_list_is_measured() {
        let folder = folder("long");
        let state = start(&folder);
        for rows in [100, 5000] {
            let list = format!("long-{rows}");
            let keys: Vec<String> = (0..rows).map(|n| format!("ai:away-{n}")).collect();
            call(&state, "lists_add", None, json!({ "list": list, "rows": keys }));
            let mut times: Vec<_> = (0..21).map(|n| {
                let start = std::time::Instant::now();
                call(&state, "lists_move", None, json!({ "list": list, "row": keys[n + 30], "before": keys[n] }));
                start.elapsed()
            }).collect();
            times.sort();
            println!("\nMEASURED service, {rows} AI rows nobody is: one move median {:?}, worst {:?}", times[10], times[20]);
        }
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_seat_that_tells_its_name_keeps_its_place() {
        let folder = folder("seat");
        let state = start(&folder);
        let ann = peer(&state, "Ann", "main");
        // A program that gives its chat no name sits down; the person pins it; later it says which chat it is.
        let client = "mcp_rust_e1_900901";
        state.register_present(client, json!({ "kind": "cursor-vscode" }).as_object().unwrap()).unwrap();
        let key = |state: &ServiceState| format!("ai:{}", state.chats().key_of(client).unwrap());
        let seat = key(&state);
        assert!(seat.starts_with("ai:seat:"), "{seat}");
        call(&state, "lists_pin", None, json!({ "row": seat }));
        state.touch_client(client, Some("cursor-vscode"), json!({ "CURSOR_SESSION_ID": "chat-9" }).as_object());
        let named = key(&state);
        assert_ne!(named, seat);
        let rows = call(&state, "lists_show", None, json!({}))["rows"].clone();
        assert_eq!((&rows[0]["key"], &rows[0]["pinned"], &rows[0]["away"]), (&json!(named), &json!(true), &json!(false)));
        assert!(rows.as_array().unwrap().iter().all(|row| row["key"] != seat.as_str()), "{rows}");
        assert!(rows.as_array().unwrap().iter().any(|row| row["key"] == ann.as_str()));
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn an_ai_that_turns_out_to_be_another_keeps_its_place() {
        let folder = folder("merge");
        let state = start(&folder);
        // The one known longest keeps its key when two are one, so the placed one is made second.
        for key in ["chat:now", "chat:before"] {
            state.identities().resolve_or_assign(crate::identities::ResolveIdentityReq { canonical_key: key.to_string(), ..Default::default() }).unwrap();
        }
        let present = json!(["ai:x", "ai:y", "ai:chat:before", "ai:chat:now"]);
        call(&state, "lists_move", None, json!({ "row": "ai:chat:before", "after": "ai:x", "present": present }));
        let stamp = state.identities().alias_stamp();
        state.identities().register_alias("chat:now", "chat:before", "same_chat").unwrap();
        assert_ne!(state.identities().alias_stamp(), stamp, "a list already asked about is asked about again");

        let shown = call(&state, "lists_show", None, json!({ "present": ["ai:x", "ai:y", "ai:chat:now"] }));
        let keys: Vec<&str> = shown["rows"].as_array().unwrap().iter().filter_map(|row| row["key"].as_str()).collect();
        assert_eq!(keys, ["ai:x", "ai:chat:now", "ai:y"]);
        // An old name still finds it.
        call(&state, "lists_pin", None, json!({ "row": "ai:chat:before", "present": present }));
        let shown = call(&state, "lists_show", None, json!({ "present": ["ai:x", "ai:y", "ai:chat:now"] }));
        assert_eq!((&shown["rows"][0]["key"], &shown["rows"][0]["pinned"]), (&json!("ai:chat:now"), &json!(true)));
        let _ = std::fs::remove_dir_all(folder);
    }
}
