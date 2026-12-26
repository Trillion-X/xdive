//! Who takes a spoken line and what each chat has heard.
use crate::chats::{program_and_chat, who_is};
use crate::state::DaemonState;
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::sync::{mpsc, MutexGuard};
use std::time::{Duration, Instant};

const PAGE: &str = include_str!("../../../../tools/talk-to-my-ais-by-voice/read-data/who-takes-it.md");
const RECENT: Duration = Duration::from_secs(180);
const SAME_BREATH: Duration = Duration::from_secs(15);
const REMEMBERED: Duration = Duration::from_secs(3600);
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

/// Who takes a spoken line, and who hears it.
#[derive(Debug, Default, PartialEq)]
pub(crate) struct Takers {
    pub who: Vec<String>,
    pub room: Vec<String>,
    pub called_by_name: bool,
    /// Somebody's name is in it, and only they can tell whether they are meant.
    pub unclear: bool,
}

#[derive(Default)]
pub(crate) struct Room {
    question: Option<Question>,
    /// Whom the screen shows as listening to the sentence that is going on.
    listening: Vec<String>,
    /// It sounded as if it was for nobody here. Only a name right after it changes that.
    unclaimed: Option<Line>,
    talked: HashMap<String, Instant>,
    told: HashMap<String, Instant>,
    /// Who may know what an AI says next, and whether it has said something since it was told anything.
    for_whom: HashMap<String, (Vec<String>, bool)>,
    lines: VecDeque<Line>,
}

impl Room {
    fn remember(&mut self, mut line: Line) {
        line.words = line.words.chars().take(300).collect();
        self.lines.retain(|line| line.when.elapsed() < REMEMBERED);
        if self.lines.len() == 40 { self.lines.pop_front(); }
        self.lines.push_back(line);
    }

    /// Nothing but a name, right after a sentence: that sentence was for them, whoever got it.
    pub(crate) fn claim(&mut self, is_only_a_name: bool, by: &[String]) -> bool {
        if let Some(line) = self.unclaimed.take().filter(|line| is_only_a_name && line.when.elapsed() < RECENT) {
            self.remember(line);
            return true;
        }
        let last = self.lines.iter_mut().rev().find(|line| line.who.is_empty()).filter(|line| is_only_a_name && line.when.elapsed() < SAME_BREATH);
        let Some(line) = last else { return false };
        let new: Vec<String> = by.iter().filter(|key| !line.keys.contains(key)).cloned().collect();
        line.keys.extend(new.iter().cloned());
        !new.is_empty()
    }

    /// What it says next can still answer something it was told before. So only those who heard all of that get to know it.
    fn is_told(&mut self, key: &str, among: &[String], is_busy: bool) {
        let (may_know, has_answered) = self.for_whom.entry(key.into()).or_insert_with(|| (among.to_vec(), true));
        if *has_answered && !is_busy { *may_know = among.to_vec(); } else { may_know.retain(|who| among.contains(who)); }
        *has_answered = false;
    }

    pub(crate) fn before(&self, key: &String) -> String {
        let unheard = |line: &&Line| line.who != *key && line.keys.contains(key) && line.when.elapsed() < REMEMBERED
            && self.told.get(key).is_none_or(|at| line.when > *at);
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

    /// Whose name is in it, among everybody who is here, also when the ears write it a little wrong.
    pub(super) fn spoken_route(&self, rows: &[Value], words: &str, policy: Option<&str>) -> Option<Value> {
        let actors: Vec<_> = rows.iter().map(|row| {
            let name = row["name"].as_str().unwrap_or("");
            json!({ "id": row["id"], "name": name, "aliases": row["aliases"].as_array().map_or(&[][..], Vec::as_slice), "heard_as": self.names.as_heard(name) })
        }).collect();
        self.route_turn(&json!({ "text": words, "actors": actors, "addressed_only": true, "spoken": true, "fast_tier_policy": policy })).ok()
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

    /// A name decides, whoever they were talking with. Without one whoever they are talking with goes on listening, in a room the last one who talked.
    /// Nobody yet: the one who was at work last.
    pub(super) fn takers(&self, rows: &[Value], chosen: &[String], words: &str, route: Option<&Value>, wait: bool) -> Takers {
        let route = route.unwrap_or(&Value::Null);
        let id_of = |who: &str| who_is(rows, who).and_then(|row| row["id"].as_str()).unwrap_or(who).to_string();
        let here: Vec<String> = chosen.iter().map(|who| id_of(who)).collect();
        let named: Vec<String> = route["targets"].as_array().into_iter().flatten().filter_map(|to| to["id"].as_str().or(to.as_str()).map(id_of)).collect();
        let is = |kind: &str| route["kind"] == kind;
        if is("addressed") && !named.is_empty() {
            let room = if named.iter().all(|who| here.contains(who)) { here } else { named.clone() };
            return Takers { who: named, room, called_by_name: true, unclear: false };
        }
        if here.iter().any(|who| who == crate::hub_ops::NOBODY) { return Takers { who: here.clone(), room: here, ..Default::default() }; }
        // "Everybody, stop" is for more than the one they talk with. "Everybody knows that" is not.
        let all = is("broadcast") && (here.len() != 1 || route["reason"] == "everybody_called_out_loud");
        let mut who = here.clone();
        if here.is_empty() || (all && here.len() == 1) {
            let mut rows: Vec<&Value> = rows.iter().collect();
            rows.sort_by(|a, b| a["idle_s"].as_f64().unwrap_or(f64::MAX).total_cmp(&b["idle_s"].as_f64().unwrap_or(f64::MAX)));
            who = rows.iter().filter_map(|row| row["id"].as_str().map(String::from)).collect();
        }
        let was_at_work_last = who.first().cloned();
        who = self.newest_first(who);
        if all {
            who.truncate(3);
        } else if who.len() > 1 {
            let key = self.line_key(&who[0], &mut None);
            let last = self.room().talked.get(&key).map(Instant::elapsed);
            if !here.is_empty() {
                match self.ask_room(rows, &who, words, wait) {
                    Some(true) => who.truncate(3),
                    Some(false) if last.is_none_or(|age| age > RECENT) => who = vec![crate::hub_ops::NOBODY.into()],
                    _ => who.truncate(1),
                }
            } else if last.is_some_and(|age| age < RECENT) {
                who.truncate(1);
            } else {
                who = if named.is_empty() { was_at_work_last.into_iter().collect() } else { named.clone() };
            }
        }
        // "Emma can you see it" or "Emma can see it": she knows at once, so she gets it too.
        if is("unclear") { who.extend(named.into_iter().filter(|one| !here.contains(one))); }
        let mut room = here;
        room.extend(who.iter().filter(|one| *one != crate::hub_ops::NOBODY).cloned());
        let mut once = std::collections::HashSet::new();
        for list in [&mut who, &mut room] { once.clear(); list.retain(|one| once.insert(one.clone())); }
        Takers { who, room, called_by_name: false, unclear: is("unclear") }
    }

    /// Whoever they called, or whoever was in front when they began, is the one they are talking with from now on. The panel shows it. What they
    /// have clicked since then counts more.
    pub(crate) fn goes_over_to(&self, who: &[String], called_by_name: bool, then: Instant) {
        let chosen = self.chosen_at(then);
        let moves = called_by_name || (chosen.is_empty() && who.len() == 1);
        if !moves || !crate::hub_ops::is_somebody(who) || who.iter().all(|who| chosen.contains(who)) { return; }
        if self.talks_with(who, then) {
            self.broadcast_ws(&json!({ "type": "room:talks_with", "actor_ids": who }));
        }
    }

    /// While the sentence is still going on, the screen shows who listens. `for_so_long` they have been talking.
    pub(crate) fn shows_who_listens(&self, words: &str, for_so_long: Duration) {
        if !self.tts_echo().somebody_talks() { return; }
        let chosen = self.chosen_at(Instant::now() - for_so_long);
        let listed = self.list_actors(None);
        let rows = listed["actors"].as_array().map_or(&[][..], Vec::as_slice);
        let route = self.spoken_route(rows, words, None).unwrap_or_default();
        // Who in a room takes it is known at the end. Until then the whole room listens, unless somebody is called.
        let who = if chosen.len() > 1 && route["kind"] != "addressed" { chosen } else { self.takers(rows, &chosen, words, Some(&route), false).who };
        self.listen(who);
    }

    /// The screen shows these as listening, and nobody any more once the sentence is over.
    pub(crate) fn listen(&self, mut who: Vec<String>) {
        who.retain(|one| one != crate::hub_ops::NOBODY);
        if std::mem::replace(&mut self.room().listening, who.clone()) != who {
            self.broadcast_ws(&json!({ "type": "room:listens", "actor_ids": who }));
        }
    }

    /// Somebody has what they are saying: whom they had chosen, or whom the screen shows as listening.
    pub(crate) fn is_listened_to(&self, chosen: &[String]) -> bool {
        crate::hub_ops::is_somebody(chosen) || !self.room().listening.is_empty()
    }

    /// A sentence they dictated and sent on is always for somebody: they pressed a key for it.
    pub(crate) fn who_takes(&self, room: &[String], words: &str) -> Takers {
        let listed = self.list_actors(None);
        let rows = listed["actors"].as_array().map_or(&[][..], Vec::as_slice);
        let mut takers = self.takers(rows, room, words, self.spoken_route(rows, words, None).as_ref(), true);
        if !crate::hub_ops::is_somebody(&takers.who) {
            takers.who = self.newest_first(room.to_vec());
            takers.who.truncate(1);
        }
        takers
    }

    /// Before an AI gets words. `among` are all who heard them.
    pub(crate) fn tells_in_room(&self, who: &str, among: &[String]) {
        let key = self.line_key(who, &mut None);
        let others_come = self.room().for_whom.get(&key).is_some_and(|(may_know, _)| among.iter().any(|one| !may_know.contains(one)));
        let is_busy = others_come && self.is_one_at_work(&[who.to_string()]);
        self.room().is_told(&key, among, is_busy);
    }

    /// What an AI hands on is for whoever its own answer is for.
    pub(crate) fn may_know_what_it_says(&self, who: &str) -> Option<Vec<String>> {
        let key = self.line_key(who, &mut None);
        self.room().for_whom.get(&key).map(|(may_know, _)| may_know.clone())
    }

    pub(crate) fn spoke_in_room(&self, who: &str, name: &str, words: &str) {
        if self.first_words().were(words) { return; }
        let (key, when) = (self.line_key(who, &mut None), Instant::now());
        let mut room = self.room();
        room.talked.insert(key.clone(), when);
        let may_know = room.for_whom.get_mut(&key).map(|(may_know, has_answered)| { *has_answered = true; may_know.clone() });
        if words.trim().is_empty() { return; }
        let keys = may_know.unwrap_or_else(|| vec![key.clone()]);
        room.remember(Line { who: key, words: format!("{name}: {words}"), when, keys });
    }

    /// It answered with a dash. What it alone was told was for nobody here, so nobody else gets to know that either.
    pub(crate) fn kept_quiet(&self, who: &str) {
        let key = self.line_key(who, &mut None);
        let mut room = self.room();
        if let Some((_, has_answered)) = room.for_whom.get_mut(&key) { *has_answered = true; }
        let Some(at) = room.told.get(&key).copied() else { return };
        if room.told.values().filter(|when| **when == at).count() == 1 { room.lines.retain(|line| line.when != at); }
    }

    pub(crate) fn said_in_room(&self, text: &str, keys: Vec<String>, when: Instant, is_for_nobody: bool) {
        let line = Line { who: String::new(), words: format!("The person: {text}"), when, keys };
        let mut room = self.room();
        if is_for_nobody { room.unclaimed = Some(line); } else { room.remember(line); }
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
            let kero = state.takers(rows, ids, "Kero, any news?", Some(&named), true);
            assert_eq!((&kero.who[..], kero.called_by_name, kero.room.len()), (&ids[2..3], true, 5));
            let all = json!({ "kind": "broadcast", "targets": ids });
            assert_eq!(state.takers(rows, ids, "Good morning, everybody", Some(&all), true).who, [ids[4].clone(), ids[0].clone(), ids[1].clone()]);
            let (got, picked) = state.whom_it_reaches(&[], &state.capture_mode("turn_dictate"));
            assert!(!picked && got.len() == 3 && got[0] == ids[4]);
            state.first_words().come_from(|_, _| Some("nobody".into()));
            assert_eq!(takes(ids), ids[4..]);
            let key = state.line_key(&ids[4], &mut None);
            state.room().talked.insert(key, Instant::now() - RECENT);
            assert_eq!(takes(&[]).len(), 1, "nobody yet: the one who was at work last");
            assert_eq!(takes(ids), ["nobody"]);
        });
    }

    /// What the person says, from the router to whoever hears it.
    fn says(state: &DaemonState, words: &str, began: Instant) -> Vec<String> {
        let decision = route_what_was_said_to(state, None, &TurnReleaseProfile::default(), words, &state.chosen_at(began));
        state.goes_over_to(&decision.target_actors, decision.called_by_name, began);
        let said = Said { called_by_name: decision.called_by_name, room: &decision.room, text: &decision.text, modality: "voice", from: None, event_id: None, for_all: false, wakes: false, answered: false };
        state.hand_over(&said, &decision.target_actors);
        decision.target_actors
    }

    fn picks(state: &DaemonState, who: &[String]) {
        state.set_targeted_actors(json!({ "actor_ids": who }).as_object().unwrap()).unwrap();
    }

    #[test]
    fn a_name_reaches_somebody_outside_the_choice_and_the_choice_goes_along() {
        with_five(|state, ids| {
            let (_, events) = state.subscribe_ws();
            let news = |kind: &str| events.try_iter().filter_map(|text| serde_json::from_str::<Value>(&text).ok()).filter(|event| event["type"] == kind).map(|event| event["actor_ids"].clone()).collect::<Vec<_>>();
            let (emma, max, kero) = (&ids[..1], &ids[1..2], &ids[2..3]);
            let reads = |who| state.voice_runtime().hear(&state.room_keys(who), Duration::ZERO, || false).map(|heard| heard.text).unwrap_or_default();
            picks(state, emma);
            assert_eq!(says(state, "The logo is too small. Kero, how far are you?", Instant::now()), kero);
            assert_eq!(state.targeted_actor_ids_snapshot(), kero);
            assert_eq!(news("room:talks_with"), [json!(kero)]);
            assert!(reads(kero).contains("The logo is too small. Kero, how far are you?"));
            assert!(!reads(emma).contains("Kero"), "what one was told alone reaches nobody else");
            assert_eq!(says(state, "And how long will it take?", Instant::now()), kero, "without a name whoever they talk with goes on listening");
            assert_eq!(says(state, "What did Emma say about it?", Instant::now()), kero, "she is only talked about");
            assert!(news("room:talks_with").is_empty());
            // They clicked somebody else while they were still talking: that counts more.
            let began = Instant::now();
            picks(state, max);
            assert_eq!(says(state, "Emma, are you there?", began), emma);
            assert_eq!(state.targeted_actor_ids_snapshot(), max);
            // Several names, and then nothing but a name: what they said right before is for him, too.
            assert_eq!(says(state, "Emma and Kero, what do you think?", Instant::now()), [emma, kero].concat());
            assert_eq!(state.targeted_actor_ids_snapshot(), [emma, kero].concat());
            picks(state, emma);
            says(state, "Is the poster done?", Instant::now());
            assert_eq!(says(state, "Ruby?", Instant::now()), ids[3..4]);
            assert!(reads(&ids[3..4]).contains("Is the poster done?"));
        });
    }

    #[test]
    fn everybody_is_called_and_a_group_of_nobody_still_hears_a_name() {
        with_five(|state, ids| {
            picks(state, &ids[..1]);
            assert_eq!(says(state, "Everybody knows that.", Instant::now()), ids[..1]);
            assert_eq!(says(state, "Can all of you hear me?", Instant::now()).len(), 3);
            assert_eq!(state.targeted_actor_ids_snapshot(), ids[..1], "a word to everybody changes nobody's choice");
            picks(state, &["nobody".into()]);
            assert!(!crate::hub_ops::is_somebody(&says(state, "Any news?", Instant::now())));
            assert_eq!(says(state, "Milo, any news?", Instant::now()), ids[4..]);
        });
    }

    #[test]
    fn who_cannot_be_told_from_the_words_gets_it_beside_the_one_they_talk_with() {
        with_five(|state, ids| {
            picks(state, &ids[..1]);
            assert_eq!(says(state, "Kero can you open the window", Instant::now()), [ids[0].clone(), ids[2].clone()]);
            assert_eq!(state.targeted_actor_ids_snapshot(), ids[..1]);
        });
    }

    #[test]
    fn while_they_still_talk_the_screen_shows_who_listens() {
        with_five(|state, ids| {
            let (_, events) = state.subscribe_ws();
            picks(state, &ids[..1]);
            state.shows_who_listens("Kero, how far", Duration::ZERO);
            assert!(!events.try_iter().any(|text| text.contains("room:listens")), "a look that comes too late shows nothing");
            state.tts_echo().a_person_talks(true);
            let shows = |words: &str| {
                state.shows_who_listens(words, Duration::ZERO);
                events.try_iter().filter_map(|text| serde_json::from_str::<Value>(&text).ok()).filter(|event| event["type"] == "room:listens").map(|event| event["actor_ids"].clone()).last()
            };
            assert_eq!(shows("The logo"), Some(json!(ids[..1])));
            assert_eq!(shows("The logo is too small."), None, "nothing new, nothing said");
            assert_eq!(shows("The logo is too small. Kero, how far"), Some(json!(ids[2..3])));
            state.listen(Vec::new());
            assert_eq!(state.targeted_actor_ids_snapshot(), ids[..1], "looking changes nobody's choice");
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
                let Takers { who, called_by_name, .. } = state.takers(&[], ids, "Any news?", route, true);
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
            room.remember(Line { who: String::new(), words: format!("{n} {}", "é".repeat(400)), when: Instant::now(), keys: vec![key.clone()] });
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
            say("Shared question.", both, first);
            read(first);
            state.spoke_in_room(&ids[0], "Emma", "Shared answer.");
            say("And you?", both, second);
            let heard = read(second);
            assert!(heard.contains("The person: Shared question.\nEmma: Shared answer."), "{heard}");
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

    #[test]
    fn a_late_answer_is_only_for_those_who_heard_the_question() {
        with_five(|state, ids| {
            let (emma, max, both) = (&ids[..1], &ids[1..2], &ids[..2]);
            let say = |text: &str, room: &[String], targets: &[String]| state.hand_over(&Said { called_by_name: false, room, text, modality: "voice", from: None, event_id: None, for_all: false, wakes: false, answered: false }, targets);
            let read = |who| state.voice_runtime().hear(&state.room_keys(who), Duration::ZERO, || false).unwrap().text;
            // They go on with somebody else, or with her, before she has answered.
            for taker in [max, emma] {
                say("Only for you.", emma, emma);
                read(emma);
                say("Now all of you.", both, taker);
                read(taker);
                state.spoke_in_room(&ids[0], "Emma", "Private answer.");
                say("Next.", both, max);
                assert!(!read(max).contains("Private"), "{taker:?}");
            }
            // Somebody hands the room's question on. The answer is for the room, too.
            state.register_present("mcp_ada", json!({ "name": "Ada" }).as_object().unwrap()).unwrap();
            say("And now?", both, &["mcp_ada".to_string()]);
            let hands_on = Said { called_by_name: false, room: &[], text: "Can you?", modality: "text", from: Some("mcp_ada"), event_id: None, for_all: false, wakes: false, answered: false };
            state.hand_over(&hands_on, &ids[2..3]);
            state.spoke_in_room(&ids[2], "Kero", "It's done.");
            say("Good.", both, max);
            assert!(read(max).contains("Kero: It's done."));
        });
        // While it is still at work the first question can be open, whatever it has said since.
        let (mut room, [emma, max]) = (Room::default(), ["emma", "max"].map(String::from));
        let mut may_know = |among: &[String], is_busy, says| {
            room.is_told(&emma, among, is_busy);
            let known = room.for_whom.get_mut(&emma).unwrap();
            known.1 = says;
            known.0.len()
        };
        let (one, all) = ([emma.clone()], [emma.clone(), max]);
        assert_eq!([may_know(&one, false, true), may_know(&all, true, true), may_know(&all, false, false), may_know(&all, false, true)], [1, 1, 2, 2]);
    }

    #[test]
    fn what_was_for_nobody_is_forgotten_unless_a_name_follows() {
        with_five(|state, ids| {
            let say = |text, called_by_name, targets| state.hand_over(&Said { called_by_name, room: ids, text, modality: "voice", from: None, event_id: None, for_all: false, wakes: false, answered: false }, targets);
            let read = |who| state.voice_runtime().hear(&state.room_keys(who), Duration::ZERO, || false).unwrap().text;
            for (next, called, is_given) in [("Any news, Emma, on that poster?", true, false), ("Any news?", false, false), ("Hey Emma!", true, true)] {
                assert_eq!(say("Dinner is ready.", false, &[])["error"], "That didn't sound like it was for anybody here. If it was, just say a name.");
                say(next, called, &ids[..1]);
                assert_eq!(read(&ids[..1]).contains("Dinner is ready."), is_given, "{next}");
            }
            // The one who got it says that it was for nobody.
            say("Kids, come here.", false, &ids[2..3]);
            state.kept_quiet(&ids[2]);
            say("Now you.", false, &ids[3..4]);
            assert!(!read(&ids[3..4]).contains("Kids"));
        });
    }

    #[test]
    fn only_a_name_picks_somebody_outside_and_the_receipt_says_who_got_it() {
        with_five(|state, ids| {
            let takes = |words: &str, chosen: &[String]| {
                let listed = state.list_actors(None);
                let everyone = json!({ "kind": "hand_out", "targets": ids });
                state.takers(listed["actors"].as_array().unwrap(), chosen, words, Some(&everyone), true).who
            };
            assert_eq!(takes("Hand out: this | that", &["nobody".into()]), ["nobody"]);
            assert_eq!(takes("Hand out: this | that", ids), ids[..1]);
            std::thread::scope(|scope| {
                let listens = scope.spawn(|| state.voice_runtime().hear(&state.room_keys(&ids[..1]), Duration::from_secs(20), || false));
                while !state.voice_runtime().somebody_listens() { std::thread::sleep(Duration::from_millis(1)); }
                let told = state.hand_over(&Said { called_by_name: false, room: ids, text: "Hi", modality: "voice", from: None, event_id: None, for_all: false, wakes: true, answered: false }, &ids[..2]);
                assert_eq!((&told["targets"], &told["target_count"], &told["delivered"]), (&json!(ids[..1]), &json!(1), &json!(true)));
                assert!(told["error"].as_str().unwrap().starts_with("Max didn't get this yet"), "{told}");
                assert!(listens.join().unwrap().is_some());
            });
        });
    }
}
