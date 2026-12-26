//! Who takes a spoken line and what each chat has heard.
use crate::chats::{program_and_chat, who_is};
use crate::state::DaemonState;
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::sync::{mpsc, MutexGuard};
use std::time::{Duration, Instant};

const PAGE: &str = include_str!("../../../../tools/talk-to-my-ais-by-voice/read-data/who-takes-it.md");
const RECENT: Duration = Duration::from_secs(180);
const WAIT: Duration = Duration::from_millis(700);

struct Question {
    words: String,
    keys: Vec<String>,
    began: Instant,
    answer: mpsc::Receiver<Option<bool>>,
}

struct Line {
    who: String,
    words: String,
    when: Instant,
    keys: Vec<String>,
}

#[derive(Default)]
pub(crate) struct Room {
    question: Option<Question>,
    talked: HashMap<String, Instant>,
    told: HashMap<String, Instant>,
    lines: VecDeque<Line>,
}

impl Room {
    fn remember(&mut self, who: String, words: String, when: Instant, keys: Vec<String>) {
        if self.lines.len() == 40 { self.lines.pop_front(); }
        self.lines.push_back(Line { who, words: words.chars().take(300).collect(), when, keys });
    }

    pub(crate) fn before(&self, key: &String) -> String {
        let unheard = |line: &&Line| line.who != *key && line.keys.contains(key) && self.told.get(key).is_none_or(|at| line.when > *at);
        let mut lines: Vec<_> = self.lines.iter().rev().filter(unheard).take(6).map(|line| line.words.as_str()).collect();
        lines.reverse();
        lines.join("\n")
    }
}

// A suggested name never overrides whom the person last talked with.
fn everybody(answer: &str, names: &[String]) -> Option<bool> {
    let normalize = |s: &str| format!(" {} ", s.to_lowercase().split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).collect::<Vec<_>>().join(" "));
    let words = normalize(answer);
    let first_name = names.iter().filter_map(|name| words.find(&normalize(name))).min().unwrap_or(words.len());
    [(" everybody ", true), (" everyone ", true), (" nobody ", false), (" no one ", false)]
        .into_iter().filter_map(|(call, all)| Some((words.find(call)?, all)))
        .filter(|(at, _)| *at < first_name).min().map(|(_, all)| all)
}

impl DaemonState {
    pub(crate) fn room(&self) -> MutexGuard<'_, Room> {
        self.room.lock().unwrap_or_else(|held| held.into_inner())
    }

    /// Whose name is in it. In a room only its own names count, so that nobody outside is heard by the sound of a name.
    pub(super) fn spoken_route(&self, rows: &[Value], chosen: &[String], words: &str, policy: Option<&str>) -> Option<Value> {
        let mut here: Vec<_> = chosen.iter().filter_map(|who| who_is(rows, who)).collect();
        if here.is_empty() { here = rows.iter().collect(); }
        let actors: Vec<_> = here.iter().map(|row| json!({
            "id": row["id"], "name": row["name"].as_str().unwrap_or(""),
            "aliases": row["aliases"].as_array().map_or(&[][..], Vec::as_slice),
        })).collect();
        self.route_turn(&json!({ "text": words, "actors": actors, "addressed_only": true, "fast_tier_policy": policy })).ok()
    }

    fn ask_room(&self, rows: &[Value], chosen: &[String], words: &str, wait: bool) -> Option<bool> {
        let mut keys = self.room_keys(chosen);
        keys.sort();
        let mut room = self.room();
        if !room.question.as_ref().is_some_and(|q| q.words == words && q.keys == keys) {
            let began = Instant::now();
            let (send, answer) = mpsc::channel();
            let model = self.first_words().model();
            let here: Vec<_> = chosen.iter().filter_map(|who| who_is(rows, who)).collect();
            let names: Vec<_> = here.iter().filter_map(|row| row["name"].as_str().map(String::from)).collect();
            let lines = here.iter().take(8).map(|row| {
                format!("{}: {}", row["name"].as_str().unwrap_or_default(), program_and_chat(row, &[]).1)
            }).collect::<Vec<_>>().join("\n");
            let (page, ask) = PAGE.split_once("\n---\n")?;
            let (page, ask) = (page.replace("{room}", &lines), ask.trim().replace("{words}", words));
            let _ = std::thread::Builder::new().name("xdive-who-takes-it".into()).spawn(move || {
                let result = model(&page, &ask).and_then(|answer| everybody(&answer, &names));
                if began.elapsed() <= WAIT { let _ = send.send(result); }
            });
            room.question = Some(Question { words: words.into(), keys, began, answer });
        }
        if !wait { return None; }
        let q = room.question.take()?;
        drop(room);
        q.answer.recv_timeout(WAIT.saturating_sub(q.began.elapsed())).ok()?
    }

    pub(crate) fn room_keys(&self, who: &[String]) -> Vec<String> {
        let mut listed = None;
        who.iter().map(|id| self.line_key(id, &mut listed)).collect()
    }

    pub(crate) fn newest_first(&self, mut ids: Vec<String>) -> Vec<String> {
        if ids.len() > 1 {
            let keys: HashMap<_, _> = ids.iter().cloned().zip(self.room_keys(&ids)).collect();
            let room = self.room();
            ids.sort_by_key(|id| std::cmp::Reverse(room.talked.get(&keys[id]).copied()));
        }
        ids
    }

    pub(super) fn takers(&self, rows: &[Value], chosen: &[String], words: &str, route: Option<&Value>, wait: bool) -> (Vec<String>, bool) {
        let route = route.unwrap_or(&Value::Null);
        let all = route["kind"] == "broadcast";
        let targets = route.get("targets").or_else(|| route.get("addressed")).and_then(Value::as_array);
        let named: Vec<_> = targets.into_iter().flatten().filter(|_| !all).filter_map(|v| {
            let id = v.as_str().or(v["id"].as_str()).or(v["name"].as_str())?;
            Some(who_is(rows, id).and_then(|row| row["id"].as_str()).unwrap_or(id).to_string())
        }).collect();
        let mut ids = super::turn_pipeline::who_is_meant(rows, chosen, &named);
        let named = ids.iter().any(|id| named.contains(id));
        if named || ids.len() == 1 { return (ids, named); }
        if ids.is_empty() {
            ids = rows.iter().filter_map(|row| row["id"].as_str().map(String::from)).collect();
        }
        ids = self.newest_first(ids);
        let Some(first) = ids.first() else { return (ids, false) };
        let key = self.line_key(first, &mut None);
        let last = self.room().talked.get(&key).map(Instant::elapsed);
        if chosen.is_empty() {
            ids.truncate(usize::from(last.is_some_and(|age| age < RECENT)));
        } else if all {
            ids.truncate(3);
        } else {
            match self.ask_room(rows, &ids, words, wait) {
                Some(true) => ids.truncate(3),
                Some(false) if last.is_none_or(|age| age > RECENT) => return (vec![crate::hub_ops::NOBODY.into()], false),
                _ => ids.truncate(1),
            }
        }
        (ids, false)
    }

    /// A sentence they dictated and sent on is always for somebody: they pressed a key for it.
    pub(crate) fn who_takes(&self, room: &[String], words: &str) -> (Vec<String>, bool) {
        let listed = self.list_actors(None);
        let rows = listed["actors"].as_array().map_or(&[][..], Vec::as_slice);
        let (mut who, named) = self.takers(rows, room, words, self.spoken_route(rows, room, words, None).as_ref(), true);
        if !crate::hub_ops::is_somebody(&who) {
            who = self.newest_first(room.to_vec());
            who.truncate(1);
        }
        (who, named)
    }

    pub(crate) fn spoke_in_room(&self, who: &str, name: &str, words: &str) {
        let (key, now) = (self.line_key(who, &mut None), Instant::now());
        let mut room = self.room();
        room.talked.insert(key.clone(), now);
        if words.trim().is_empty() { return; }
        // A private typed question can be newer than the last spoken one.
        let heard = room.lines.iter().rev().find(|line| line.keys.contains(&key));
        let keys = heard.filter(|line| room.told.get(&key).is_none_or(|at| line.when >= *at))
            .map(|line| line.keys.clone()).unwrap_or_else(|| vec![key.clone()]);
        room.remember(key, format!("{name}: {words}"), now, keys);
    }

    pub(crate) fn said_in_room(&self, text: &str, keys: Vec<String>, when: Instant) {
        self.room().remember(String::new(), format!("The person: {text}"), when, keys);
    }

    pub(crate) fn told_in_room(&self, key: String, when: Instant) {
        let mut room = self.room();
        room.talked.insert(key.clone(), when);
        room.told.insert(key, when);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::said::Said;
    use crate::voice::turn_pipeline::{route_what_was_said_to, TurnReleaseProfile};

    fn with_five(test: impl FnOnce(&DaemonState, &[String])) {
        let dir = std::env::temp_dir().join(format!("xdive-room-{}-{:?}", std::process::id(), std::thread::current().id()));
        std::fs::create_dir_all(&dir).unwrap();
        let state = DaemonState::new(crate::state::DaemonConfig {
            enable_native_engines: false, http_port: 0, auto_approve_rules_path: dir.join("rules.json"), ..Default::default()
        });
        let ids = ["Emma", "Max", "Kero", "Ruby", "Milo"].map(|name| {
            let id = format!("bot-{name}");
            state.register_present(&id, json!({ "name": name }).as_object().unwrap()).unwrap();
            id
        });
        test(&state, &ids);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_name_wins_and_otherwise_the_last_one_takes_it() {
        with_five(|state, ids| {
            let profile = TurnReleaseProfile::default();
            let takes = |chosen: &[String]| route_what_was_said_to(state, None, &profile, "Any news?", chosen).target_actors;
            assert_eq!(takes(ids), ids[..1]);
            state.hand_over(&Said { called_by_name: false, room: &ids[4..], text: "Hi", modality: "text", from: None, event_id: None, for_all: false, wakes: false, answered: false }, &ids[4..]);
            assert_eq!(takes(ids), ids[4..]);
            assert_eq!(takes(&[]), ids[4..]);
            assert_eq!(takes(&["nobody".into()]), ["nobody"]);
            let listed = state.list_actors(None);
            let rows = listed["actors"].as_array().unwrap();
            let named = json!({ "kind": "addressed", "targets": [{ "id": ids[2] }] });
            assert_eq!(state.takers(rows, ids, "Kero, any news?", Some(&named), true), (ids[2..3].to_vec(), true));
            let all = json!({ "kind": "broadcast", "targets": ids });
            assert_eq!(state.takers(rows, ids, "Good morning, everybody", Some(&all), true).0, [ids[4].clone(), ids[0].clone(), ids[1].clone()]);
            let (got, picked) = state.whom_it_reaches(&[], &state.capture_mode("turn_dictate"));
            assert!(!picked && got.len() == 3 && got[0] == ids[4]);
            state.first_words().come_from(|_, _| Some("nobody".into()));
            assert_eq!(takes(ids), ids[4..]);
            let key = state.line_key(&ids[4], &mut None);
            state.room().talked.insert(key, Instant::now() - RECENT);
            assert!(takes(&[]).is_empty());
            assert_eq!(takes(ids), ["nobody"]);
        });
    }

    /// Pressed, said and sent on by the app: one of them gets it, too. What somebody types reaches everybody they chose.
    #[test]
    fn a_dictated_sentence_goes_to_one_and_a_typed_one_to_all() {
        with_five(|state, ids| {
            state.first_words().come_from(|_, _| Some("nobody".into()));
            let sends = |text: &str, modality: &str, who: &[String]| {
                let line = json!({ "targeted_actor_ids": who, "text": text, "modality": modality, "invoke_bridge": false });
                crate::socket::dispatch_op(state, "actor_steer", line.as_object().unwrap(), None, None).unwrap()["targets"].clone()
            };
            assert_eq!(sends("Any news?", "text", ids), json!(ids));
            assert_eq!(sends("Any news?", "voice", &ids[3..4]), json!(ids[3..4]));
            assert_eq!(sends("Any news?", "voice", ids), json!(ids[3..4]), "the last one, and never nobody");
        });
    }

    #[test]
    fn only_a_timely_everybody_or_nobody_before_a_name_counts() {
        assert_eq!(everybody("Blue Bird, then everyone.", &["Blue Bird".into()]), None);
        assert_eq!(everybody("Nobody, including Blue Bird.", &["Blue Bird".into()]), Some(false));
        with_five(|state, ids| {
            let takes = || route_what_was_said_to(state, None, &TurnReleaseProfile::default(), "How is it going?", ids).target_actors;
            for (reply, n) in [(Some("Everyone, even Emma"), 3), (Some("everybody"), 3), (Some("Max, everybody"), 1), (Some("Ruby"), 1), (None, 1)] {
                state.first_words().come_from(move |_, _| reply.map(String::from));
                assert_eq!(takes(), ids[..n], "{reply:?}");
            }
            state.first_words().come_from(|_, _| Some("No one.".into()));
            assert_eq!(takes(), ["nobody"]);
            let (send, calls) = mpsc::channel();
            state.first_words().come_from(move |page, ask| {
                if page.starts_with("Somebody sits") {
                    send.send((page.to_string(), ask.to_string())).unwrap();
                    std::thread::sleep(WAIT + Duration::from_millis(80));
                    return Some("everybody".into());
                }
                None
            });
            state.set_targeted_actors(json!({ "actor_ids": ids }).as_object().unwrap()).unwrap();
            state.thinks_of_first_words("How is it going?");
            let (page, ask) = calls.recv_timeout(Duration::from_secs(2)).unwrap();
            assert!(page.contains("Emma:") && !page.contains("{now}") && ask.contains("How is it going?"));
            std::thread::sleep(WAIT + Duration::from_millis(150));
            let start = Instant::now();
            assert_eq!(takes(), ids[..1]);
            assert!(start.elapsed() < WAIT && calls.try_recv().is_err());
        });
    }

    #[test]
    fn only_somebody_not_called_by_name_can_hand_it_on_or_answer_with_a_dash() {
        with_five(|state, ids| {
            let named = json!({ "kind": "addressed", "targets": [{ "id": ids[0] }] });
            for route in [None, Some(&named)] {
                let (who, called_by_name) = state.takers(&[], ids, "Any news?", route, true);
                let said = Said { room: ids, called_by_name, text: "Any news?", modality: "voice", from: None, event_id: None, for_all: false, wakes: false, answered: false };
                state.hand_over(&said, &who);
                let heard = state.voice_runtime().hear(&state.room_keys(&who), Duration::ZERO, || false).unwrap().text;
                assert_eq!(heard.contains("They called you by name, so answer."), route.is_some());
                assert_eq!(heard.contains("xdive_steer"), route.is_none());
                assert_eq!(heard.contains("dash"), route.is_none());
            }
        });
    }

    #[test]
    fn only_the_latest_six_unheard_lines_fit_and_old_rooms_are_forgotten() {
        let mut room = Room::default();
        let key = "chat".to_string();
        for n in 0..45 {
            room.remember(String::new(), format!("{n} {}", "é".repeat(400)), Instant::now(), vec![key.clone()]);
        }
        assert_eq!(room.lines.len(), 40);
        let before = room.before(&key);
        assert!(before.starts_with("39 ") && before.lines().count() == 6);
        assert!(before.lines().all(|line| line.chars().count() == 300));
    }

    #[test]
    fn a_line_to_one_alone_and_its_answer_never_reach_another() {
        with_five(|state, ids| {
            let (both, first, second) = (&ids[..2], &ids[..1], &ids[1..2]);
            let say = |text, room, targets| state.hand_over(&Said { called_by_name: false, room, text, modality: "voice", from: None, event_id: None, for_all: false, wakes: false, answered: false }, targets);
            let read = |who| state.voice_runtime().hear(&state.room_keys(who), Duration::ZERO, || false).unwrap().text;
            say("Only for you.", first, first);
            assert_eq!(read(first), "Only for you.");
            state.spoke_in_room(&ids[0], "Emma", "Private answer.");
            assert_eq!(say("For later.", both, &[])["error"], "That didn't sound like it was for anybody here. If it was, just say a name.");
            say("Shared question.", both, first);
            assert!(read(first).contains("For later."));
            state.spoke_in_room(&ids[0], "Emma", "Shared answer.");
            say("And you?", both, second);
            let heard = read(second);
            assert!(heard.contains("For later.\nThe person: Shared question.\nEmma: Shared answer."), "{heard}");
            assert!(!heard.contains("Only for you") && !heard.contains("Private answer"));
            say("Next.", both, both);
            let (one, two) = (read(first), read(second));
            assert!(one.contains("Max is asked too") && one.contains("And you?") && !one.contains("Shared answer"));
            assert!(two.contains("Emma is asked too") && !two.contains("Before that"));
            let private = Said { room: first, called_by_name: false, text: "Private note.", modality: "text", from: None, event_id: None, for_all: false, wakes: false, answered: false };
            state.hand_over(&private, first);
            state.spoke_in_room(&ids[0], "Emma", "Private reply.");
            say("Back together.", both, second);
            assert!(!read(second).contains("Private"));
        });
    }
}
