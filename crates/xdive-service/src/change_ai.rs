//! Another name or face for an AI, asked for by an AI: the tool `xdive_change_ai`. It answers in words.
//!
//! What the person chose themselves, an AI never changes on itself. When an AI changes another one, that is the person's
//! wish, so it counts like their own choice.

use crate::chats::who_is;
use crate::state::{ServiceError, ServiceState};
use serde_json::{json, Map, Value};
use std::path::{Path, PathBuf};

/// A set of faces: a folder with its pictures, in `avatars/` or in itself, and often a `style.json` that says more.
struct Set {
    id: String,
    pictures: Vec<String>,
    /// Any emoji is a face of this set, not only the ones it has a picture of.
    every_emoji: bool,
}

/// Every set in `folders`, found and put in order as the app does. A set in a later folder takes the place of one with its
/// name in an earlier one, so the person's own win over the ones that ship.
fn sets_in(folders: &[PathBuf]) -> Vec<Set> {
    let pictures = |dir: &Path| -> Vec<String> {
        let mut names: Vec<String> = std::fs::read_dir(dir).into_iter().flatten().flatten().map(|file| file.path())
            .filter(|path| path.extension().and_then(|e| e.to_str()).is_some_and(|e| ["png", "jpg", "jpeg", "webp"].contains(&e.to_lowercase().as_str())))
            .filter_map(|path| Some(path.file_stem()?.to_str()?.to_string()))
            .collect();
        names.sort();
        names
    };
    let mut sets: Vec<Set> = Vec::new();
    for folder in folders {
        let mut dirs: Vec<PathBuf> = std::fs::read_dir(folder).into_iter().flatten().flatten().map(|entry| entry.path()).filter(|path| path.is_dir()).collect();
        dirs.sort();
        for dir in dirs {
            let said: Value = std::fs::read(dir.join("style.json")).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
            let folder_name = dir.file_name().and_then(|n| n.to_str()).unwrap_or("");
            let id = said["id"].as_str().filter(|id| !id.trim().is_empty()).unwrap_or(folder_name).trim().to_lowercase();
            let mut found = pictures(&dir.join("avatars"));
            if found.is_empty() {
                found = pictures(&dir);
            }
            if found.is_empty() || id.starts_with('.') {
                continue;
            }
            let set = Set { id, pictures: found, every_emoji: said["every_emoji"] == true };
            match sets.iter().position(|there| there.id == set.id) {
                Some(at) => sets[at] = set,
                None => sets.push(set),
            }
        }
    }
    sets
}

/// Where the sets are on this computer: the ones that ship, beside the service in the app or in the repository it was built
/// from, then the person's own folder.
fn folders() -> Vec<PathBuf> {
    let own = std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".xdive/avatar-styles"));
    let exe = std::env::current_exe().ok();
    let beside = exe.as_ref().and_then(|exe| Some(exe.parent()?.parent()?.join("Resources/xdive_XdiveClient.bundle")));
    let in_app = beside.into_iter().flat_map(|bundle| [bundle.join("AvatarPacks"), bundle.join("Contents/Resources/AvatarPacks")]);
    let here: Vec<PathBuf> = exe.into_iter().chain(std::env::current_dir().ok()).collect();
    let in_repository = here.iter().flat_map(|path| path.ancestors()).map(|root| root.join("app/Sources/XdiveClient/AvatarPacks"));
    let shipped = in_app.chain(in_repository).find(|dir| dir.is_dir());
    shipped.into_iter().chain(own).collect()
}

/// One emoji and nothing else: a single picture, a flag, or one that several code points make.
fn one_emoji(said: &str) -> bool {
    let c: Vec<char> = said.chars().collect();
    let flag = |x: &char| ('\u{1F1E6}'..='\u{1F1FF}').contains(x);
    let starts = c.first().is_some_and(|&first| first >= '\u{2190}' && !first.is_alphabetic() && !first.is_whitespace());
    let joins = |w: &[char]| w[0] == '\u{200D}' || matches!(w[1], '\u{200D}' | '\u{FE0F}' | '\u{20E3}' | '\u{1F3FB}'..='\u{1F3FF}' | '\u{E0020}'..='\u{E007F}');
    starts && ((c.len() == 2 && c.iter().all(flag)) || c.windows(2).all(joins))
}

fn plain(name: &str) -> String {
    name.trim().to_lowercase().replace(['-', '_'], " ")
}

/// How many letters have to change to make one word of the other.
fn apart(a: &str, b: &str) -> usize {
    let b: Vec<char> = b.chars().collect();
    let mut row: Vec<usize> = (0..=b.len()).collect();
    for (i, x) in a.chars().enumerate() {
        let mut before = std::mem::replace(&mut row[0], i + 1);
        for (j, y) in b.iter().enumerate() {
            let here = (before + usize::from(x != *y)).min(row[j] + 1).min(row[j + 1] + 1);
            before = std::mem::replace(&mut row[j + 1], here);
        }
    }
    row[b.len()]
}

/// The face somebody means, as "set/name", and the other pictures the words fit as well. `""` takes it back.
///
/// Just "fox" is enough: the one of the set the AI already `wears` is taken, else the first set's, one called exactly that
/// before one that only has the word in its name. What nothing fits names the closest ones.
fn face(said: &str, sets: &[Set], wears: &str) -> Result<(String, Vec<String>), String> {
    let said = said.trim();
    if said.is_empty() {
        return Ok((String::new(), Vec::new()));
    }
    let (set, name) = said.split_once('/').map_or((None, said), |(set, name)| (Some(set), name));
    let wanted = plain(name);
    // An emoji that reads as text by itself needs the mark that makes it a picture.
    let emoji = one_emoji(name.trim()).then(|| match name.trim() {
        one if one.chars().count() == 1 && one < "\u{1F000}" => format!("{one}\u{FE0F}"),
        one => one.to_string(),
    });
    let there: Vec<&Set> = sets.iter().filter(|s| set.is_none_or(|set| plain(set) == plain(&s.id))).collect();
    if let Some(emoji) = &emoji {
        if let Some(set) = there.iter().find(|s| s.every_emoji) {
            return Ok((format!("{}/{emoji}", set.id), Vec::new()));
        }
    }
    let every: Vec<(&str, &str, String)> = sets.iter().flat_map(|s| s.pictures.iter().map(move |p| (s.id.as_str(), p.as_str(), plain(p)))).collect();
    let mine = |id: &str| there.iter().any(|s| s.id == id);
    let worn = wears.split_once('/').map_or("", |(set, _)| set);
    let mut fits: Vec<(bool, bool, String)> = every.iter()
        .filter(|(id, _, p)| mine(id) && (*p == wanted || p.split(' ').any(|word| word == wanted)))
        .map(|(id, p, spoken)| (*id != worn, *spoken != wanted, format!("{id}/{p}")))
        .collect();
    // In the sets' order where nothing else tells them apart.
    fits.sort_by_key(|(elsewhere, partly, _)| (*elsewhere, *partly));
    let mut fits = fits.into_iter().map(|(_, _, face)| face);
    if let Some(first) = fits.next() {
        return Ok((first, fits.collect()));
    }
    // Pictures whose name holds the word or nearly is it, those of the set that was said first.
    let mut close: Vec<(usize, bool, String)> = every.iter().filter_map(|(id, p, spoken)| {
        let holds = !wanted.is_empty() && (spoken.contains(&wanted) || wanted.contains(spoken.as_str()));
        let far = if *spoken == wanted { 0 } else if holds { 1 } else { apart(&wanted, spoken) + 1 };
        (far <= 1 + (wanted.chars().count() / 3).max(1)).then(|| (far, !mine(id), format!("{id}/{p}")))
    }).collect();
    close.sort();
    let no_set = set.filter(|_| there.is_empty()).map(|set| format!("There is no set called {set}. "));
    let what = match (&no_set, set) {
        (Some(no_set), _) => no_set.clone(),
        (None, Some(set)) => format!("The set {set} has no picture called {name}. "),
        (None, None) => format!("There is no picture called {name}. "),
    };
    Err(if close.is_empty() {
        format!("{what}The sets are: {}.", sets.iter().map(|s| s.id.as_str()).collect::<Vec<_>>().join(", "))
    } else {
        format!("{what}The closest are: {}.", close.into_iter().take(5).map(|(_, _, face)| face).collect::<Vec<_>>().join(", "))
    })
}

/// Changes the name, the face or both of `who`, or of the AI that asks, and says what happened.
fn change(state: &ServiceState, req: &Map<String, Value>, client: Option<&str>, sets: impl FnOnce() -> Vec<Set>) -> Result<String, String> {
    let said = |key: &str| req.get(key).and_then(Value::as_str).map(str::trim);
    let name = said("name").filter(|name| !name.is_empty());
    if name.is_none() && said("face").is_none() {
        return Err("Say a new name, a face, or both.".to_string());
    }
    let listed = state.list_actors(None);
    let rows = listed["actors"].as_array().map_or(&[][..], Vec::as_slice);
    let me = client.and_then(|client| who_is(rows, client));
    let who = said("who").filter(|who| !who.is_empty());
    let target = match who {
        Some(who) => Some(who_is(rows, who).ok_or_else(|| {
            let here: Vec<&str> = rows.iter().filter_map(|row| row["name"].as_str()).collect();
            format!("Nobody here is called {who}. Here are: {}.", here.join(", "))
        })?),
        None => me,
    };
    let text = |row: Option<&Value>, key: &str| row.and_then(|row| row[key].as_str()).unwrap_or("").to_string();
    let id = Some(text(target, "id")).filter(|id| !id.is_empty()).or_else(|| client.filter(|_| who.is_none()).map(str::to_string));
    let Some(id) = id else { return Err("I can't tell who you are here. Say whose with who.".to_string()) };
    let itself = who.is_none() && client.is_some() || me.zip(target).is_some_and(|(me, target)| me["id"] == target["id"]);
    // Its connection while it has one, else the key that stays.
    let key = match state.chats().key_of(&id) {
        Some(_) => id.clone(),
        None => Some(text(target, "canonical_key")).filter(|key| !key.is_empty()).unwrap_or_else(|| id.clone()),
    };

    // Both are looked at before either is changed.
    if let Some(name) = name {
        if name.chars().count() > 40 || name.chars().any(char::is_control) {
            return Err("A name is at most 40 characters, on one line.".to_string());
        }
        // An AI that names itself can have the name of one that rests: it goes on where that one left off.
        let others: Vec<Value> = rows.iter().filter(|row| !itself || row["rests"] != true).cloned().collect();
        if who_is(&others, name).is_some_and(|other| other["id"] != id.as_str()) {
            return Err(format!("Somebody here is called {name} already. Pick another name."));
        }
    }
    let face = said("face").map(|said| face(said, &sets(), &text(target, "character"))).transpose()?;

    let was = Some(text(target, "name")).filter(|name| !name.is_empty()).unwrap_or_else(|| "that AI".to_string());
    let mut body = Map::from_iter([("lock_as_user".to_string(), json!(!itself))]);
    body.extend(name.map(|name| ("name".to_string(), json!(name))));
    body.extend(face.as_ref().map(|(face, _)| ("character".to_string(), json!(face))));
    let done = state.rename_peer_identity(&key, &body).map_err(|why| why.message().to_string())?;

    let (subject, is, has) = if itself { ("You".to_string(), "are", "have") } else { (was.clone(), "is", "has") };
    let mut did: Vec<String> = Vec::new();
    let mut stays: Vec<String> = Vec::new();
    if let Some(name) = name {
        match done["identity"]["call_name"].as_str() {
            Some(now) if now != name => stays.push(format!("The person chose the name {now}, so it stays.")),
            _ => did.push(format!("{is} called {name} now")),
        }
    }
    let mut others = None;
    if let Some((face, also)) = face {
        if done["character"].as_str().unwrap_or("") != face {
            stays.push(format!("The person chose {} face, so it stays.", if itself { "your".to_string() } else { format!("{was}'s") }));
        } else if face.is_empty() {
            did.push(format!("{has} the usual face again"));
        } else {
            let picture = face.split_once('/').map_or("", |(_, picture)| picture);
            let worn = if one_emoji(picture) { format!("the face {picture}") } else { format!("the {}'s face", plain(picture)) };
            did.push(format!("{has} {worn}{}", if name.is_some() { "" } else { " now" }));
            others = (!also.is_empty()).then(|| format!("There are others: {}.", also.join(", ")));
        }
    }
    let did = (!did.is_empty()).then(|| format!("{subject} {}.", did.join(" and ")));
    Ok(did.into_iter().chain(others).chain(stays).collect::<Vec<_>>().join(" "))
}

/// The operation `change_ai`.
pub(crate) fn change_ai(state: &ServiceState, req: &Map<String, Value>, client: Option<&str>) -> Result<Value, ServiceError> {
    change(state, req, client, || sets_in(&folders())).map(Value::String).map_err(ServiceError::BadRequest)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::ServiceConfig;

    fn set(id: &str, pictures: &[&str], every_emoji: bool) -> Set {
        Set { id: id.to_string(), pictures: pictures.iter().map(ToString::to_string).collect(), every_emoji }
    }

    fn some_sets() -> Vec<Set> {
        vec![
            set("emoji", &["1f98a"], true),
            set("flat-cool-animals", &["fox", "capybara", "owl"], false),
            set("pastel-vinyl-toys", &["sky-seal", "smiling-fox"], false),
            set("retro-badge-animals", &["owl"], false),
        ]
    }

    #[test]
    fn a_face_is_named_by_its_set_and_picture_by_an_emoji_or_by_a_word() {
        let sets = some_sets();
        let found = |said: &str| face(said, &sets, "").map(|(face, _)| face);
        for (said, meant) in [("flat-cool-animals/fox", "flat-cool-animals/fox"), ("Flat Cool Animals/Fox", "flat-cool-animals/fox"),
            ("fox", "flat-cool-animals/fox"), ("sky seal", "pastel-vinyl-toys/sky-seal"), ("capybara", "flat-cool-animals/capybara"),
            ("emoji/🦊", "emoji/🦊"), ("🦩", "emoji/🦩"), ("🇨🇦", "emoji/🇨🇦"), ("🧑\u{200D}🚀", "emoji/🧑\u{200D}🚀"), ("❤", "emoji/❤\u{FE0F}"), ("", "")] {
            assert_eq!(found(said).as_deref(), Ok(meant), "{said}");
        }
        // A word that several pictures fit: the set the AI wears, else the first, and the others are told.
        for (said, wears, meant, others) in [("fox", "", "flat-cool-animals/fox", "pastel-vinyl-toys/smiling-fox"),
            ("fox", "pastel-vinyl-toys/sky-seal", "pastel-vinyl-toys/smiling-fox", "flat-cool-animals/fox"),
            ("owl", "", "flat-cool-animals/owl", "retro-badge-animals/owl"),
            ("Owl", "retro-badge-animals/owl", "retro-badge-animals/owl", "flat-cool-animals/owl"),
            ("owl", "emoji/🦊", "flat-cool-animals/owl", "retro-badge-animals/owl"),
            ("pastel-vinyl-toys/fox", "flat-cool-animals/owl", "pastel-vinyl-toys/smiling-fox", "")] {
            let (face, also) = face(said, &sets, wears).unwrap();
            assert_eq!((face.as_str(), also.join(", ").as_str()), (meant, others), "{said}, wearing {wears}");
        }
        assert_eq!(found("flat-cool-animals/foz").unwrap_err(), "The set flat-cool-animals has no picture called foz. The closest are: flat-cool-animals/fox.");
        assert_eq!(found("cool-animals/fox").unwrap_err(), "There is no set called cool-animals. The closest are: flat-cool-animals/fox, pastel-vinyl-toys/smiling-fox.");
        assert!(found("zzzzzzzz").unwrap_err().contains("The sets are: emoji, flat-cool-animals"));
        assert!(found("🦊🦊").is_err() && found("flat-cool-animals/🦊").is_err());
    }

    #[test]
    fn the_sets_are_found_by_their_folders_and_the_persons_own_win() {
        // Their own set of a shipped name takes its place, and its turn in the list.
        let root = std::env::temp_dir().join(format!("xdive-face-sets-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let file = |path: &str, text: &str| {
            let path = root.join(path);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, text).unwrap();
        };
        file("own/animals/My-Dog.png", "");
        file("own/zoo/cat.png", "");
        file("shipped/animals/avatars/fox.webp", "");
        file("shipped/all/style.json", r#"{ "id": "emoji", "every_emoji": true }"#);
        file("shipped/all/avatars/1f98a.webp", "");
        file("shipped/notes/readme.txt", "");
        let sets = sets_in(&[root.join("shipped"), root.join("own")]);
        let found: Vec<(&str, &[String], bool)> = sets.iter().map(|s| (s.id.as_str(), &s.pictures[..], s.every_emoji)).collect();
        assert_eq!(found, [("emoji", &["1f98a".to_string()][..], true), ("animals", &["My-Dog".to_string()][..], false), ("zoo", &["cat".to_string()][..], false)]);
        std::fs::remove_dir_all(&root).unwrap();
        // The ones in the repository this is built from, whatever is in them today.
        assert!(sets_in(&folders()).iter().any(|s| s.id == "dimensional-studio"));
    }

    #[test]
    fn an_ai_changes_itself_and_others_and_never_what_the_person_chose_for_it() {
        let dir = std::env::temp_dir().join(format!("xdive-change-ai-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let state = ServiceState::new(ServiceConfig { enable_native_engines: false, auto_approve_rules_path: dir.join("auto-approve-rules.json"), ..Default::default() });
        for (client, thread) in [("mcp_rust_1a_900601", "thread-1"), ("mcp_rust_1b_900602", "thread-2")] {
            let came = json!({ "kind": "claude-code", "where": { "T3CODE_THREAD_ID": thread, "CLAUDE_CODE_SESSION_ID": thread } });
            state.register_present(client, came.as_object().unwrap()).unwrap();
        }
        let row = |thread: &str| state.list_actors(None)["actors"].as_array().unwrap().iter().find(|row| row["thread_id"] == thread).unwrap().clone();
        let name = |thread: &str| row(thread)["name"].as_str().unwrap().to_string();
        let worn = |thread: &str| row(thread)["character"].as_str().unwrap_or("").to_string();
        let ask = |asks: Value| change(&state, asks.as_object().unwrap(), Some("mcp_rust_1a_900601"), some_sets);
        let other = name("thread-2");

        assert_eq!(ask(json!({ "name": "Biscuit", "face": "fox" })).unwrap(),
            "You are called Biscuit now and have the fox's face. There are others: pastel-vinyl-toys/smiling-fox.");
        assert_eq!((name("thread-1"), worn("thread-1")), ("Biscuit".to_string(), "flat-cool-animals/fox".to_string()));
        assert_eq!(row("thread-1")["named_by_you"], false, "its own choice is not the person's");
        assert_eq!(ask(json!({ "name": "Waffle" })).unwrap(), "You are called Waffle now.", "what it chose itself it can change");

        // The other one: the person's wish, so it counts as theirs.
        assert_eq!(ask(json!({ "who": other, "name": "Vupas", "face": "🦊" })).unwrap(), format!("{other} is called Vupas now and has the face 🦊."));
        assert_eq!((worn("thread-2"), row("thread-2")["named_by_you"].clone()), ("emoji/🦊".to_string(), json!(true)));
        let second = |asks: Value| change(&state, asks.as_object().unwrap(), Some("mcp_rust_1b_900602"), some_sets);
        assert_eq!(second(json!({ "name": "Rex", "face": "capybara" })).unwrap(), "The person chose the name Vupas, so it stays. The person chose your face, so it stays.");
        assert_eq!((name("thread-2"), worn("thread-2")), ("Vupas".to_string(), "emoji/🦊".to_string()));

        assert_eq!(ask(json!({ "name": "vupas" })).unwrap_err(), "Somebody here is called vupas already. Pick another name.");
        assert!(ask(json!({ "who": "Nobody", "face": "fox" })).unwrap_err().starts_with("Nobody here is called Nobody. Here are: "));
        assert!(ask(json!({ "name": "Toast", "face": "no-such/thing" })).is_err());
        assert_eq!(name("thread-1"), "Waffle", "nothing changes when one of the two is not there");
        assert_eq!(ask(json!({ "who": "Vupas", "face": "" })).unwrap(), "Vupas has the usual face again.");
        assert_eq!(worn("thread-2"), "");

        // As the service is asked: by the tool's operation, from the AI that calls, with the sets it finds itself.
        let asks = json!({ "who": "Vupas", "face": "dimensional-studio/lisa" });
        let said = crate::socket::dispatch_op(&state, "change_ai", asks.as_object().unwrap(), Some("mcp_rust_1a_900601"), None).unwrap();
        assert_eq!(said, json!("Vupas has the lisa's face now."));
        assert_eq!(worn("thread-2"), "dimensional-studio/lisa");
    }
}
