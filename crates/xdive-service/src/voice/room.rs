//! Who takes a spoken line and what each chat has heard.
use crate::chats::who_is;
use crate::state::ServiceState;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::MutexGuard;
use std::time::{Duration, Instant};

const RECENT: Duration = Duration::from_secs(180);
const SAME_BREATH: Duration = Duration::from_secs(15);
const REMEMBERED: Duration = Duration::from_secs(3600);
const AI_RELAY_DEDUP: Duration = Duration::from_secs(10);
const MAX_AI_RELAY_HOPS: u32 = 6;

struct Line {
    who: String,
    words: String,
    when: Instant,
    keys: Vec<String>,
    /// Somebody was called in it, so it was for them.
    was_called: bool,
}

/// Who takes a spoken line, and who hears it.
#[derive(Debug, Default, PartialEq)]
pub(crate) struct Takers {
    pub who: Vec<String>,
    pub room: Vec<String>,
    pub called_by_name: bool,
}

#[derive(Default)]
pub(crate) struct Room {
    /// Whom the screen shows as listening to the sentence that is going on.
    listening: Vec<String>,
    talked: HashMap<String, Instant>,
    spoke: HashMap<String, Instant>,
    told: HashMap<String, Instant>,
    /// Who may know what an AI says next, and whether it has said something since it was told anything.
    for_whom: HashMap<String, (Vec<String>, bool)>,
    lines: VecDeque<Line>,
    missed_voice: HashSet<String>,
    /// When the person last called one of us by name, whether that one could answer or not.
    called: Option<Instant>,
    /// User/room-configured group call-names (empty by default — zero hardcoded English words).
    group_call_names: Vec<String>,
    /// Consecutive AI-to-AI room speech relays since the last human utterance (caps infinite ping-pong).
    ai_relay_hops: u32,
    /// Recent `(speaker_key, target_key, normalized_text)` relays to prevent echo/retry double-wakes.
    recent_ai_relays: HashMap<(String, String, String), Instant>,
}

impl Room {
    #[cfg(test)]
    pub(crate) fn set_group_call_names(&mut self, names: Vec<String>) {
        self.group_call_names = names
            .into_iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect();
    }

    pub(crate) fn kept_out(&mut self, keys: Vec<String>) {
        self.missed_voice.extend(keys);
    }

    pub(crate) fn add_notice(&mut self, key: &str, line: &mut String) {
        if self.missed_voice.remove(key) {
            line.push_str("\n(Somebody else spoke too. xDive kept their words out.)");
        }
    }


    fn remember(&mut self, mut line: Line) {
        line.words = line.words.chars().take(300).collect();
        self.lines.retain(|line| line.when.elapsed() < REMEMBERED);
        if self.lines.len() == 40 { self.lines.pop_front(); }
        self.lines.push_back(line);
    }

    /// Nothing but a name, right after a sentence that called nobody: that sentence was for them, whoever got it. What nobody got is not kept.
    pub(crate) fn claim(&mut self, by: &[String]) -> bool {
        let last = self.lines.iter_mut().rev().find(|line| line.who.is_empty()).filter(|line| !line.was_called && line.when.elapsed() < SAME_BREATH);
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

    #[cfg(test)]
    pub(crate) fn was_all_earlier(&mut self, by: Duration) {
        for at in self.talked.values_mut().chain(self.spoke.values_mut()).chain(self.called.as_mut()) { *at -= by; }
    }

    pub(crate) fn before(&self, key: &String) -> String {
        let unheard = |line: &&Line| line.who != *key && line.keys.contains(key) && line.when.elapsed() < REMEMBERED
            && self.told.get(key).is_none_or(|at| line.when > *at);
        let mut lines: Vec<_> = self.lines.iter().rev().filter(unheard).take(6).map(|line| line.words.as_str()).collect();
        lines.reverse();
        lines.join("\n")
    }
}

/// Everybody, for words that name nobody. One that rests is only among them when it is one of `chosen`.
fn last_at_work_first(rows: &[Value], chosen: &[String]) -> Vec<String> {
    let mut rows: Vec<&Value> = rows.iter().filter(|row| row["rests"] != true || chosen.iter().any(|one| row["id"] == one.as_str())).collect();
    rows.sort_by(|a, b| a["idle_s"].as_f64().unwrap_or(f64::MAX).total_cmp(&b["idle_s"].as_f64().unwrap_or(f64::MAX)));
    rows.iter().filter_map(|row| row["id"].as_str().map(String::from)).collect()
}

impl ServiceState {
    pub(crate) fn room(&self) -> MutexGuard<'_, Room> {
        self.room.lock().unwrap_or_else(|held| held.into_inner())
    }

    /// When the person and one of us last said something to each other.
    pub(crate) fn last_talked(&self) -> Option<Instant> {
        let room = self.room();
        room.talked.values().copied().chain(room.called).max()
    }

    /// Whose name is in it, among everybody who is here, also when the ears write it a little wrong.
    pub(super) fn spoken_route(&self, rows: &[Value], words: &str, policy: Option<&str>) -> Option<Value> {
        let mut actors: Vec<_> = rows.iter().map(|row| {
            let name = row["name"].as_str().unwrap_or("");
            json!({ "id": row["id"], "name": name, "aliases": row["aliases"].as_array().map_or(&[][..], Vec::as_slice), "heard_as": self.names.as_heard(name) })
        }).collect();
        let mut group_names = self.room().group_call_names.clone();
        if group_names.is_empty() {
            let cfg = crate::voice::fast_reply::read_coordinator_config_at(
                self.voice_runtime().coordinator_config_path(),
            );
            if let Some(arr) = cfg.get("group_call_names").and_then(Value::as_array) {
                group_names = arr
                    .iter()
                    .filter_map(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(String::from)
                    .collect();
            }
        }
        if let Some((first, rest)) = group_names.split_first() {
            actors.push(json!({
                "id": "__room_group__",
                "kind": "group",
                "name": first,
                "aliases": rest,
                "heard_as": self.names.as_heard(first),
            }));
        }
        self.route_turn(&json!({ "text": words, "actors": actors, "addressed_only": true, "spoken": true, "fast_tier_policy": policy })).ok()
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
    /// With nobody chosen that is whoever talked with them a moment ago, or the only AI there is. Anything else they say to other people in the room, and
    /// it is for nobody, whoever they talk about.
    pub(super) fn takers(&self, rows: &[Value], chosen: &[String], route: Option<&Value>) -> Takers {
        let route = route.unwrap_or(&Value::Null);
        let id_of = |who: &str| who_is(rows, who).and_then(|row| row["id"].as_str()).unwrap_or(who).to_string();
        let here: Vec<String> = chosen.iter().map(|who| id_of(who)).collect();
        let named: Vec<String> = route["targets"].as_array().into_iter().flatten().filter_map(|to| to["id"].as_str().or(to.as_str()).map(id_of)).collect();
        let is = |kind: &str| route["kind"] == kind;
        if is("addressed") && !named.is_empty() {
            let room = if named.iter().all(|who| here.contains(who)) { here } else { named.clone() };
            return Takers { who: named, room, called_by_name: true };
        }
        // "Everybody, stop" is for everybody who is awake, however many are chosen. "Everybody knows that" is not.
        let called_all = is("broadcast") && route["reason"] == "everybody_called_out_loud";
        if !called_all && here.iter().any(|who| who == crate::hub_ops::NOBODY) {
            return Takers { who: here.clone(), room: here, ..Default::default() };
        }
        let all = called_all || (is("broadcast") && here.len() > 1);
        let mut who = if here.is_empty() || called_all {
            let mut who = last_at_work_first(rows, &here);
            who.retain(|one| called_all || !self.is_own_voice_partner(one));
            who
        } else {
            here.clone()
        };
        who = self.newest_first(who);
        // Everybody is everybody. Else it is one.
        if !all && !here.is_empty() {
            who.truncate(1);
        } else if let (false, Some(last)) = (all, who.first()) {
            let key = self.line_key(last, &mut None);
            let is_talking = self.room().talked.get(&key).is_some_and(|at| at.elapsed() < RECENT);
            if !is_talking {
                let chats: Vec<String> = who.iter().filter(|one| !self.peer_supports_live_stream(one)).cloned().collect();
                who = if chats.len() > 1 { vec![crate::hub_ops::NOBODY.into()] } else if chats.is_empty() { who } else { chats };
            }
            who.truncate(1);
        }
        let mut room: Vec<String> = here.into_iter().filter(|one| one.as_str() != crate::hub_ops::NOBODY).collect();
        room.extend(who.iter().filter(|one| *one != crate::hub_ops::NOBODY).cloned());
        let mut once = std::collections::HashSet::new();
        for list in [&mut who, &mut room] { once.clear(); list.retain(|one| once.insert(one.clone())); }
        Takers { who, room, called_by_name: false }
    }

    /// Whoever they called is the one they are talking with from now on. The panel shows it. What they have clicked since then counts more, and
    /// nobody is chosen by a guess: with the next sentence it is asked anew.
    pub(crate) fn goes_over_to(&self, who: &[String], called_by_name: bool, then: Instant) {
        if !called_by_name || !crate::hub_ops::is_somebody(who) { return; }
        let chosen = self.chosen_at(then);
        let (were, are) = (self.room_keys(&chosen), self.room_keys(who));
        if are.iter().all(|who| were.contains(who)) { return; }
        if self.talks_with(who, then) {
            self.broadcast_ws(&json!({ "type": "room:talks_with", "actor_ids": who, "ago_ms": then.elapsed().as_millis() as u64 }));
        }
    }

    /// While the sentence is still going on, the screen shows who listens. `for_so_long` they have been talking.
    pub(crate) fn shows_who_listens(&self, words: &str, for_so_long: Duration) {
        let chosen = self.chosen_at(Instant::now() - for_so_long);
        let listed = self.list_actors(None);
        let rows = listed["actors"].as_array().map_or(&[][..], Vec::as_slice);
        let route = self.spoken_route(rows, words, None).unwrap_or_default();
        // Who in a room takes it is known at the end. Until then the whole room listens, unless somebody is called.
        let who = if chosen.len() > 1 && route["kind"] != "addressed" { chosen } else { self.takers(rows, &chosen, Some(&route)).who };
        // The sentence can be over by now.
        if self.tts_echo().somebody_talks() { self.listen(who); }
    }

    /// The screen shows these as listening, and nobody any more once the sentence is over.
    pub(crate) fn listen(&self, mut who: Vec<String>) {
        who.retain(|one| one != crate::hub_ops::NOBODY);
        if std::mem::replace(&mut self.room().listening, who.clone()) != who {
            self.broadcast_ws(&json!({ "type": "room:listens", "actor_ids": who }));
            if let [one] = &who[..] { self.turned_to(one); }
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
        let mut takers = self.takers(rows, room, self.spoken_route(rows, words, None).as_ref());
        if !crate::hub_ops::is_somebody(&takers.who) {
            takers.who = self.newest_first(if room.is_empty() { last_at_work_first(rows, room) } else { room.to_vec() });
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
        let (key, when) = (self.line_key(who, &mut None), Instant::now());
        let mut room = self.room();
        room.talked.insert(key.clone(), when);
        room.spoke.insert(key.clone(), when);
        let may_know = room.for_whom.get_mut(&key).map(|(may_know, has_answered)| { *has_answered = true; may_know.clone() });
        if words.trim().is_empty() { return; }
        let keys = may_know.unwrap_or_else(|| vec![key.clone()]);
        room.remember(Line { who: key, words: format!("{name}: {words}"), when, keys, was_called: false });
    }

    /// It answered with a dash. What it alone was told was for nobody here, so nobody else gets to know that either.
    pub(crate) fn kept_quiet(&self, who: &str) {
        let key = self.line_key(who, &mut None);
        let mut room = self.room();
        if let Some((_, has_answered)) = room.for_whom.get_mut(&key) { *has_answered = true; }
        // Nor were they talking with it: that ended with the last thing it said itself.
        match room.spoke.get(&key).copied() { Some(at) => room.talked.insert(key.clone(), at), None => room.talked.remove(&key) };
        let Some(at) = room.told.get(&key).copied() else { return };
        if room.told.values().filter(|when| **when == at).count() == 1 { room.lines.retain(|line| line.when != at); }
    }

    pub(crate) fn said_in_room(&self, text: &str, keys: Vec<String>, when: Instant, was_called: bool) {
        let mut room = self.room();
        room.ai_relay_hops = 0;
        if was_called { room.called = Some(when); }
        room.remember(Line { who: String::new(), words: text.to_string(), when, keys, was_called });
    }

    /// Delivers an AI's spoken room line (`xdive_say`) immediately to any addressed or explicitly targeted
    /// room participants through the ONE canonical `hand_over_with_turn` path (zero hardcoded actor names,
    /// strict self-exclusion, 10s duplicate guard, and bounded AI-to-AI hop cap reset by human speech).
    pub(crate) fn deliver_ai_room_speech(
        &self,
        speaker_id: &str,
        text: &str,
        explicit_targets: &[String],
        event_id: &str,
        started_at_turn: Option<u64>,
    ) -> Vec<String> {
        let trimmed = text.trim();
        if speaker_id.trim().is_empty() || trimmed.is_empty() {
            return Vec::new();
        }
        let listed = self.list_actors(None);
        let rows = listed["actors"].as_array().map_or(&[][..], Vec::as_slice);
        if rows.is_empty() {
            return Vec::new();
        }
        let mut cache = Some(listed.clone());
        let speaker_key = self.line_key(speaker_id, &mut cache);
        let id_of = |who: &str| who_is(rows, who).and_then(|row| row["id"].as_str()).unwrap_or(who).to_string();

        let candidates: Vec<String> = if !explicit_targets.is_empty() {
            explicit_targets
                .iter()
                .map(|t| t.trim())
                .filter(|t| !t.is_empty())
                .map(id_of)
                .collect()
        } else if let Some(route) = self.spoken_route(rows, trimmed, None) {
            if route["kind"] == "addressed" {
                route["targets"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|to| to["id"].as_str().or(to.as_str()).map(id_of))
                    .collect()
            } else if route["kind"] == "broadcast" && route["reason"] == "everybody_called_out_loud" {
                last_at_work_first(rows, &[])
            } else {
                Vec::new()
            }
        } else {
            Vec::new()
        };

        let mut seen = HashSet::new();
        let mut targets = Vec::new();
        for target_id in candidates {
            if target_id.is_empty() || target_id == crate::hub_ops::NOBODY {
                continue;
            }
            let target_key = self.line_key(&target_id, &mut cache);
            if target_key == speaker_key {
                continue;
            }
            if seen.insert(target_key) {
                targets.push(target_id);
            }
        }
        if targets.is_empty() {
            return Vec::new();
        }

        let norm = trimmed.to_lowercase();
        let kept: Vec<String> = {
            let mut room = self.room();
            room.recent_ai_relays.retain(|_, at| at.elapsed() < AI_RELAY_DEDUP);
            if room.ai_relay_hops >= MAX_AI_RELAY_HOPS {
                return Vec::new();
            }
            let now = Instant::now();
            let mut out = Vec::new();
            for target_id in targets {
                let target_key = self.line_key(&target_id, &mut cache);
                let dedup = (speaker_key.clone(), target_key, norm.clone());
                if room.recent_ai_relays.contains_key(&dedup) {
                    continue;
                }
                room.recent_ai_relays.insert(dedup, now);
                out.push(target_id);
            }
            if out.is_empty() {
                return Vec::new();
            }
            room.ai_relay_hops += 1;
            out
        };

        let mut room_members = Vec::with_capacity(kept.len() + 1);
        room_members.push(speaker_id.to_string());
        room_members.extend(kept.iter().cloned());
        let _ = self.hand_over_with_turn(
            &crate::said::Said {
                called_by_name: true,
                room: &room_members,
                text: trimmed,
                modality: "voice",
                speaker: None,
                from: Some(speaker_id),
                event_id: Some(event_id),
                for_all: false,
                wakes: true,
                answered: false,
            },
            &kept,
            started_at_turn,
        );
        kept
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

    fn with_five(test: impl FnOnce(&ServiceState, &[String])) {
        let dir = std::env::temp_dir().join(format!("xdive-room-{}-{:?}", std::process::id(), std::thread::current().id()));
        std::fs::create_dir_all(&dir).unwrap();
        let state = ServiceState::new(crate::state::ServiceConfig {
            enable_native_engines: false, turn_router_dylib: Some(crate::state::tests_router()), http_port: 0, auto_approve_rules_path: dir.join("rules.json"), ..Default::default()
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
            let takes = |chosen: &[String]| route_what_was_said_to(state, &profile, "Any news?", chosen).target_actors;
            assert_eq!(takes(ids), ids[..1]);
            state.hand_over(&Said { speaker: None, called_by_name: false, room: &ids[4..], text: "Hi", modality: "text", from: None, event_id: None, for_all: false, wakes: false, answered: false }, &ids[4..]);
            assert_eq!(takes(ids), ids[4..]);
            assert_eq!(takes(&[]), ids[4..]);
            let with = |words: &str| route_what_was_said_to(state, &profile, words, &[]).target_actors;
            assert_eq!(with("What did Emma say about it?"), ids[4..], "she is only talked about, and never all who are here");
            assert_eq!(with("Kero can you open the window?"), ids[4..], "without a break behind the name it may as well be about him");
            assert_eq!(takes(&["nobody".into()]), ["nobody"]);
            let listed = state.list_actors(None);
            let rows = listed["actors"].as_array().unwrap();
            let named = json!({ "kind": "addressed", "targets": [{ "id": ids[2] }] });
            let kero = state.takers(rows, ids, Some(&named));
            assert_eq!((&kero.who[..], kero.called_by_name, kero.room.len()), (&ids[2..3], true, 5));
            let all = json!({ "kind": "broadcast", "targets": ids });
            assert_eq!(state.takers(rows, ids, Some(&all)).who, [&ids[4..], &ids[..4]].concat(), "everybody, and first whoever talked last");
            let (got, picked) = state.whom_it_reaches(&[], &state.capture_mode("turn_dictate"));
            assert!(!picked && got.len() == 3 && got[0] == ids[4]);
            let key = state.line_key(&ids[4], &mut None);
            state.room().talked.insert(key, Instant::now() - RECENT);
            assert_eq!(takes(&[]), ["nobody"], "that long ago, they talk to somebody else in the room");
            for words in ["What did Emma say about it?", "Did Emma ask Kero?", "Emma is working on the logo.", "Emma is coming too?", "Wait, Emma already left?", "Emma can you see it?", "Everybody knows that."] {
                assert_eq!(with(words), ["nobody"], "whoever is only talked about gets nothing: {words}");
            }
            // Fresh room has zero hardcoded English group words: "Everybody, stop." does not hijack until configured.
            assert_eq!(with("Everybody, stop."), ["nobody"]);
            state.room().set_group_call_names(vec!["Everybody".into()]);
            assert_eq!(with("Everybody knows that."), ["nobody"], "non-vocative mention still reaches nobody");
            assert_eq!(with("Everybody, stop.").len(), ids.len());
            let one = listed["actors"].as_array().unwrap()[..1].to_vec();
            assert_eq!(state.takers(&one, &[], None).who, [one[0]["id"].as_str().unwrap()], "the only AI there is");
            assert_eq!(state.who_takes(&[], "Any news?").who.len(), 1, "but what they dictated and sent is for somebody");
            assert_eq!(takes(ids), ids[4..], "without a name whoever they talked with last goes on listening");
        });
    }

    #[test]
    fn whoever_rests_hears_only_when_picked_or_called() {
        with_five(|state, ids| {
            let mut rows = state.list_actors(None)["actors"].as_array().unwrap().clone();
            rows.retain(|row| ids[..2].iter().any(|id| row["id"] == id.as_str()));
            let sleeps = |who: &[String]| rows.iter().cloned().map(|mut row| { if who.iter().any(|id| row["id"] == id.as_str()) { row["rests"] = json!(true); } row }).collect::<Vec<_>>();
            let (one, both) = (sleeps(&ids[1..2]), sleeps(ids));
            assert_eq!(state.takers(&one, &[], None).who, ids[..1], "the only one awake has it");
            assert!(state.takers(&both, &[], None).who.is_empty(), "a sentence for somebody in the room wakes nobody");
            let all = json!({ "kind": "broadcast", "reason": "everybody_called_out_loud" });
            assert_eq!(state.takers(&one, &[], Some(&all)).who, ids[..1], "everybody is who is awake");
            assert_eq!(state.takers(&both, &ids[1..2], None).who, ids[1..2], "picked");
            assert_eq!(state.takers(&both, &ids[1..2], Some(&all)).who, ids[1..2], "picked, and nobody else is woken");
            assert_eq!(state.takers(&both, &[], Some(&json!({ "kind": "addressed", "targets": [{ "id": ids[1] }] }))).who, ids[1..2], "called");
        });
    }

    /// What the person says, from the router to whoever hears it.
    fn says(state: &ServiceState, words: &str, began: Instant) -> Vec<String> {
        let decision = route_what_was_said_to(state, &TurnReleaseProfile::default(), words, &state.chosen_at(began));
        state.goes_over_to(&decision.target_actors, decision.called_by_name, began);
        let said = Said { speaker: None, called_by_name: decision.called_by_name, room: &decision.room, text: &decision.text, modality: "voice", from: None, event_id: None, for_all: false, wakes: false, answered: false };
        state.hand_over(&said, &decision.target_actors);
        decision.target_actors
    }

    fn picks(state: &ServiceState, who: &[String]) {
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
            // What was for one of them alone stays there, however quickly somebody else is called.
            for (alone, next) in [("How much do I earn?", "Emma, stop."), ("How much do I earn?", "Thanks, Emma."), ("How much do I earn?", "Emma. Stop. Emma?"), ("Max, how much do I earn?", "Emma?")] {
                picks(state, max);
                assert_eq!(says(state, alone, Instant::now()), max);
                assert_eq!(says(state, next, Instant::now()), emma);
                assert!(!reads(emma).contains("earn"), "{alone} {next}");
            }
        });
    }

    #[test]
    fn everybody_is_called_and_a_group_of_nobody_still_hears_a_name() {
        with_five(|state, ids| {
            state.room().set_group_call_names(vec!["Squad".into(), "Todos".into()]);
            picks(state, &ids[..1]);
            assert_eq!(says(state, "Squad knows that.", Instant::now()), ids[..1]);
            assert_eq!(says(state, "Squad, can you hear me?", Instant::now()).len(), ids.len(), "configured group call-name reaches everybody");
            assert_eq!(says(state, "Todos, paren.", Instant::now()).len(), ids.len(), "non-English group call-name works identically");
            assert_eq!(state.targeted_actor_ids_snapshot(), ids[..1], "a word to everybody changes nobody's choice");
            picks(state, &["nobody".into()]);
            assert!(!crate::hub_ops::is_somebody(&says(state, "Any news?", Instant::now())));
            assert_eq!(says(state, "Milo, any news?", Instant::now()), ids[4..]);
        });
    }

    #[test]
    fn a_guess_chooses_nobody_and_a_dash_ends_it() {
        with_five(|state, ids| {
            state.spoke_in_room(&ids[1], "Max", "The poster is done.");
            assert_eq!(says(state, "Great, and the flyer?", Instant::now()), ids[1..2], "whoever spoke to them a moment ago");
            assert!(state.targeted_actor_ids_snapshot().is_empty());
            state.room().was_all_earlier(RECENT - Duration::from_secs(1));
            assert_eq!(says(state, "Dinner is ready.", Instant::now()), ids[1..2]);
            state.kept_quiet(&ids[1]);
            state.room().was_all_earlier(Duration::from_secs(2));
            assert_eq!(says(state, "Are you coming?", Instant::now()), ["nobody"], "they talk to somebody else in the room");
        });
    }

    #[test]
    fn a_question_about_somebody_stays_with_the_one_they_talk_with() {
        with_five(|state, ids| {
            picks(state, &ids[..1]);
            for words in ["Kero is working on the logo.", "Wait, Kero already left?", "Kero can you open the window?"] {
                assert_eq!(says(state, words, Instant::now()), ids[..1], "{words}");
            }
            assert_eq!(state.targeted_actor_ids_snapshot(), ids[..1]);
            // In a group with the last one who talked.
            picks(state, &ids[..2]);
            says(state, "Max, any news?", Instant::now());
            assert_eq!(says(state, "Emma can you see it?", Instant::now()), ids[1..2]);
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
    fn only_somebody_not_called_by_name_can_hand_it_on_or_answer_with_a_dash() {
        with_five(|state, ids| {
            let named = json!({ "kind": "addressed", "targets": [{ "id": ids[0] }] });
            for route in [None, Some(&named)] {
                let Takers { who, called_by_name, .. } = state.takers(&[], ids, route);
                let said = Said { speaker: None, room: ids, called_by_name, text: "Any news?", modality: "voice", from: None, event_id: None, for_all: false, wakes: false, answered: false };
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
            room.remember(Line { who: String::new(), words: format!("{n} {}", "é".repeat(400)), when: Instant::now(), keys: vec![key.clone()], was_called: false });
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
            let say = |text, room, targets| state.hand_over(&Said { speaker: None, called_by_name: false, room, text, modality: "voice", from: None, event_id: None, for_all: false, wakes: false, answered: false }, targets);
            let read = |who| state.voice_runtime().hear(&state.room_keys(who), Duration::ZERO, || false).unwrap().text;
            say("Only for you.", first, first);
            assert_eq!(read(first), "[voice · not checked] Only for you.");
            state.spoke_in_room(&ids[0], "Emma", "Private answer.");
            say("Shared question.", both, first);
            read(first);
            state.spoke_in_room(&ids[0], "Emma", "Shared answer.");
            say("And you?", both, second);
            let heard = read(second);
            assert!(heard.contains("[voice · not checked] Shared question.\nEmma: Shared answer."), "{heard}");
            assert!(!heard.contains("Only for you") && !heard.contains("Private answer"));
            say("Next.", both, both);
            let (one, two) = (read(first), read(second));
            assert!(one.contains("Max is asked too") && one.contains("And you?") && !one.contains("Shared answer"));
            assert!(two.contains("Emma is asked too") && !two.contains("Before that"));
            let private = Said { speaker: None, room: first, called_by_name: false, text: "Private note.", modality: "text", from: None, event_id: None, for_all: false, wakes: false, answered: false };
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
            let say = |text: &str, room: &[String], targets: &[String]| state.hand_over(&Said { speaker: None, called_by_name: false, room, text, modality: "voice", from: None, event_id: None, for_all: false, wakes: false, answered: false }, targets);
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
            let hands_on = Said { speaker: None, called_by_name: false, room: &[], text: "Can you?", modality: "text", from: Some("mcp_ada"), event_id: None, for_all: false, wakes: false, answered: false };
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
    fn what_was_for_nobody_is_forgotten_whatever_follows() {
        with_five(|state, ids| {
            let nobody = ["nobody".to_string()];
            let say = |text, room: &[String], called_by_name, targets: &[String]| state.hand_over(&Said { speaker: None, called_by_name, room, text, modality: "voice", from: None, event_id: None, for_all: false, wakes: false, answered: false }, targets);
            let read = |who| state.voice_runtime().hear(&state.room_keys(who), Duration::ZERO, || false).unwrap().text;
            for (next, called) in [("Any news, Emma, on that poster?", true), ("Any news?", false), ("Hey Emma!", true), ("Emma!", true)] {
                assert!(say("Dinner is ready.", &nobody, false, &[])["error"].as_str().unwrap().starts_with("Nobody got that."));
                say(next, &ids[..1], called, &ids[..1]);
                assert!(!read(&ids[..1]).contains("Dinner"), "{next}");
            }
            // The one who got it says that it was for nobody.
            say("Kids, come here.", ids, false, &ids[2..3]);
            state.kept_quiet(&ids[2]);
            say("Now you.", ids, false, &ids[3..4]);
            assert!(!read(&ids[3..4]).contains("Kids"));
        });
    }

    #[test]
    fn only_a_name_picks_somebody_outside_and_the_receipt_says_who_got_it() {
        with_five(|state, ids| {
            let takes = |chosen: &[String]| {
                let listed = state.list_actors(None);
                let everyone = json!({ "kind": "hand_out", "targets": ids });
                state.takers(listed["actors"].as_array().unwrap(), chosen, Some(&everyone)).who
            };
            assert_eq!(takes(&["nobody".into()]), ["nobody"]);
            assert_eq!(takes(ids), ids[..1]);
            std::thread::scope(|scope| {
                let listens = scope.spawn(|| state.voice_runtime().hear(&state.room_keys(&ids[..1]), Duration::from_secs(20), || false));
                while !state.voice_runtime().somebody_listens() { std::thread::sleep(Duration::from_millis(1)); }
                let told = state.hand_over(&Said { speaker: None, called_by_name: false, room: ids, text: "Hi", modality: "voice", from: None, event_id: None, for_all: false, wakes: true, answered: false }, &ids[..2]);
                assert_eq!((&told["targets"], &told["target_count"], &told["delivered"]), (&json!(ids[..1]), &json!(1), &json!(true)));
                assert!(told["error"].as_str().unwrap().starts_with("Max didn't get this yet"), "{told}");
                assert!(listens.join().unwrap().is_some());
            });
        });
    }

    #[test]
    fn everybody_called_out_loud_reaches_everyone_awake_even_with_several_chosen() {
        with_five(|state, ids| {
            let mut rows = state.list_actors(None)["actors"].as_array().unwrap().clone();
            rows.iter_mut()
                .find(|row| row["id"] == ids[4].as_str())
                .unwrap()["rests"] = json!(true);
            let everybody = json!({ "kind": "broadcast", "reason": "everybody_called_out_loud" });
            let got = state.takers(&rows, &ids[..2], Some(&everybody)).who;
            assert_eq!(got.len(), 4, "everybody awake hears it: {got:?}");
            assert!(ids[..4].iter().all(|id| got.contains(id)), "{got:?}");
            assert!(!got.contains(&ids[4]), "a resting AI is not woken");

            let other = json!({ "kind": "broadcast", "targets": ids });
            assert_eq!(state.takers(&rows, &ids[..2], Some(&other)).who, ids[..2]);

            picks(state, &ids[..2]);
            state.room().set_group_call_names(vec!["Everybody".into()]);
            assert_eq!(says(state, "Everybody, stop.", Instant::now()).len(), ids.len());
        });
    }

    #[test]
    fn everybody_called_out_loud_reaches_everyone_awake_even_in_an_empty_group() {
        with_five(|state, ids| {
            let mut rows = state.list_actors(None)["actors"].as_array().unwrap().clone();
            rows.iter_mut()
                .find(|row| row["id"] == ids[4].as_str())
                .unwrap()["rests"] = json!(true);
            let nobody = ["nobody".to_string()];
            let everybody = json!({ "kind": "broadcast", "reason": "everybody_called_out_loud" });
            let got = state.takers(&rows, &nobody, Some(&everybody));
            assert_eq!(got.who.len(), 4, "everybody awake hears it: {:?}", got.who);
            assert!(ids[..4].iter().all(|id| got.who.contains(id)), "{:?}", got.who);
            assert!(!got.who.contains(&ids[4]), "a resting AI is not woken");
            assert!(
                !got.room.iter().any(|one| one == crate::hub_ops::NOBODY),
                "room must not keep nobody: {:?}",
                got.room
            );

            // Ordinary words and other broadcasts into an empty group still reach nobody.
            assert_eq!(state.takers(&rows, &nobody, None).who, nobody);
            let other = json!({ "kind": "broadcast", "targets": ids });
            assert_eq!(state.takers(&rows, &nobody, Some(&other)).who, nobody);

            picks(state, &nobody);
            state.room().set_group_call_names(vec!["Everybody".into()]);
            assert_eq!(says(state, "Everybody, stop.", Instant::now()).len(), ids.len());
            assert_eq!(says(state, "Everybody knows that.", Instant::now()), nobody);
            assert_eq!(says(state, "Any news?", Instant::now()), nobody);
            assert_eq!(state.targeted_actor_ids_snapshot(), nobody);
        });
    }

    #[test]
    fn ai_say_addressed_by_name_wakes_target_excludes_self_and_bounds_hops() {
        with_five(|state, ids| {
            let heard = |actor: &str| -> Option<String> {
                let res = crate::socket::dispatch_op(
                    state,
                    "listen",
                    json!({ "timeout_s": 0 }).as_object().unwrap(),
                    Some(actor),
                    None,
                )
                .unwrap();
                res["text"].as_str().map(String::from)
            };

            // Emma speaks addressing Max by name ("Hi, Max! ..."): Max receives it immediately with FROM_AN_AI framing.
            let delivered = state.deliver_ai_room_speech(&ids[0], "Hi, Max! Please check the build.", &[], "line-1", None);
            assert_eq!(delivered, vec![ids[1].clone()]);
            let max_msg = heard(&ids[1]).expect("Max must receive Emma's addressed room utterance immediately");
            assert!(max_msg.contains("Emma") && max_msg.contains("Please check the build."), "{max_msg}");
            assert!(heard(&ids[0]).is_none(), "speaker never wakes itself");
            assert!(heard(&ids[2]).is_none(), "unaddressed actors stay quiet");

            // Duplicate identical text within 10s is suppressed.
            assert!(state.deliver_ai_room_speech(&ids[0], "Hi, Max! Please check the build.", &[], "line-1-dup", None).is_empty());

            // Max replies addressing Emma by name: Emma receives it immediately!
            let reply = state.deliver_ai_room_speech(&ids[1], "Hi, Emma! Build is green.", &[], "line-2", None);
            assert_eq!(reply, vec![ids[0].clone()]);
            let emma_msg = heard(&ids[0]).expect("Emma must receive Max's reply immediately");
            assert!(emma_msg.contains("Max") && emma_msg.contains("Build is green."), "{emma_msg}");

            // Unaddressed monologue wakes nobody.
            assert!(state.deliver_ai_room_speech(&ids[0], "Finished checking the files.", &[], "line-3", None).is_empty());

            // Self-addressing never wakes self.
            assert!(state.deliver_ai_room_speech(&ids[0], "Hi, Emma!", &[], "line-self", None).is_empty());

            // Hop cap stops infinite AI ping-pong after MAX_AI_RELAY_HOPS (2 used so far; 4 more succeed, 7th blocked).
            for i in 0..(MAX_AI_RELAY_HOPS - 2) {
                let got = state.deliver_ai_room_speech(&ids[0], &format!("Hi, Kero! Ping {i}."), &[], &format!("hop-{i}"), None);
                assert_eq!(got, vec![ids[2].clone()], "hop {i} should deliver");
            }
            assert!(
                state.deliver_ai_room_speech(&ids[0], "Hi, Kero! Over cap.", &[], "hop-over", None).is_empty(),
                "must stop after MAX_AI_RELAY_HOPS"
            );

            // Human speaking resets the AI relay hop counter cleanly.
            state.said_in_room("Keep going.", vec![], Instant::now(), false);
            assert_eq!(
                state.deliver_ai_room_speech(&ids[0], "Hi, Kero! After human reset.", &[], "hop-after-human", None),
                vec![ids[2].clone()]
            );
        });
    }
}
