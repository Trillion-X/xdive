//! What somebody says to AIs, typed or spoken, takes one road. Here it is written into the room and handed to each AI it is for, and
//! when one of them can't get it, that is said in plain words.

use crate::hub_ops::NOBODY;
use crate::state::ServiceState;
use serde_json::{json, Map, Value};
use std::time::Instant;

/// One line, and how it came.
pub struct Said<'a> {
    pub called_by_name: bool,
    pub room: &'a [String],
    pub text: &'a str,
    pub modality: &'a str,
    pub speaker: Option<&'a crate::voice::speaker_gate::Speaker>,
    /// The connection it came over. None is the person at this computer.
    pub from: Option<&'a str>,
    /// Its place among the room's messages, when it has one already.
    pub event_id: Option<&'a str>,
    /// Nobody was picked: it is for whoever is here.
    pub for_all: bool,
    /// May it wake a chat? If not, it waits until the chat listens.
    pub wakes: bool,
    /// xdive answers it itself when no AI gets it.
    pub answered: bool,
}

/// How an AI says that a line wasn't for it.
pub(crate) fn is_a_dash(words: &str) -> bool {
    words.trim().chars().all(|c| matches!(c, '-' | '.' | '\u{2013}' | '\u{2014}' | '\u{2026}'))
}

/// Whoever was told a line this way has a turn of its own now, and answers in it.
pub(crate) fn begins_a_turn(told: &Value) -> bool {
    match told["mode"].as_str() {
        Some("live_ws_stream") => told["delivered"] != false,
        mode => matches!(mode, Some("wake" | "steer" | "coalesced" | "heard" | "door" | "answers_at_once")),
    }
}

pub(crate) fn is_missed(told: &Value) -> bool {
    matches!(told["mode"].as_str(), Some("setup_required" | "inbox_only" | "skipped_kicked")) || (told["mode"] == "live_ws_stream" && told["delivered"] == false)
}

/// "Emma?", and not a word more.
fn is_only_names<'a>(text: &str, names: impl Iterator<Item = &'a str>) -> bool {
    let words = |text: &str| text.split(|c: char| !c.is_alphanumeric()).filter(|word| !word.is_empty()).map(str::to_lowercase).collect::<Vec<_>>();
    let names = words(&names.collect::<Vec<_>>().join(" "));
    words(text).iter().all(|word| names.contains(word))
}

impl ServiceState {
    /// Whom a spoken line reaches, and whether it was meant for somebody: those it was said to, or else those the person has chosen. With
    /// neither, it is for everybody who is here. `row` is how they were heard. A way for AIs that listen all the time reaches only those, and
    /// so does every line said hands free to nobody in particular: it never wakes an AI that takes turns.
    pub fn whom_it_reaches(&self, said_to: &[String], row: &Value) -> (Vec<String>, bool) {
        let meant = if said_to.is_empty() { self.targeted_actor_ids_snapshot() } else { said_to.to_vec() };
        self.reaches(meant, row)
    }

    pub(crate) fn reaches(&self, meant: Vec<String>, row: &Value) -> (Vec<String>, bool) {
        let for_somebody = !meant.is_empty();
        let mut reaches = if for_somebody { meant } else { self.collect_broadcast_actor_targets(None) };
        reaches.retain(|who| who != NOBODY);
        if row["route_only_to_live_stream_capable"] == true || (row["vad_auto_endpoint"] == true && !for_somebody) {
            reaches.retain(|who| self.peer_supports_live_stream(who));
        }
        if !for_somebody && row["vad_auto_endpoint"] != true {
            reaches = self.newest_first(reaches);
            reaches.truncate(3);
        }
        (reaches, for_somebody)
    }

    /// Is one of these AIs at work right now?
    pub fn is_one_at_work(&self, who: &[String]) -> bool {
        let (listed, doing) = (self.list_actors(None), self.ais_at_work());
        let rows = listed["actors"].as_array().map_or(&[][..], Vec::as_slice);
        let chats: Vec<&Value> = who.iter().filter_map(|who| crate::chats::who_is(rows, who)).flat_map(|row| [&row["thread_id"], &row["session_id"]]).collect();
        doing.iter().filter(|ai| ai["state"] == "working").any(|ai| [&ai["id"], &ai["session"]].iter().any(|chat| chat.is_string() && chats.contains(chat)))
    }

    fn why_nobody_got_it(&self) -> String {
        let somebody_is_here = self.list_actors(None)["actors"].as_array().is_some_and(|rows| !rows.is_empty());
        format!("Nobody got that. {}", if somebody_is_here { "Say a name, or click somebody." } else { "No AI is here yet." })
    }

    /// Hands a line to these AIs. Back comes who got it, and why somebody didn't. An AI's kind decides when it gets the words, never whether.
    pub fn hand_over(&self, said: &Said, targets: &[String]) -> Value {
        self.hand_over_with_turn(said, targets, None)
    }

    /// Hands a line to these AIs while preserving the caller's explicit `started_at_turn` across
    /// `enqueue_heard_line` and `dispatch_with_rules` so concurrent turns never bleed turn_numbers.
    pub fn hand_over_with_turn(&self, said: &Said, targets: &[String], started_at_turn: Option<u64>) -> Value {
        let effective_turn_number = started_at_turn.unwrap_or_else(|| self.current_turn_number());
        // What an AI sends stands under its name, and reaches the others as its words, not as the person's.
        let from = said.from.map(|ai| self.who(ai).map_or_else(|| "Another AI".to_string(), |who| who.call_name));
        let (words, modality) = match &from {
            Some(name) => (crate::wake::words_of_an_ai(name, said.text), crate::wake::FROM_AN_AI),
            None => (said.text.to_string(), said.modality),
        };
        let mut event = Map::from_iter([
            ("actor_id".to_string(), json!(said.from.unwrap_or("actor:person"))),
            ("actor_name".to_string(), json!(from.as_deref().unwrap_or("You"))),
            ("mine".to_string(), json!(from.is_none())),
            ("modality".to_string(), json!(modality)),
            ("text".to_string(), json!(said.text)),
            ("partial".to_string(), json!(false)),
        ]);
        if modality == "voice" {
            event.insert("speaker".into(), json!(said.speaker.unwrap_or(&Default::default())));
        }
        if let Some(id) = said.event_id.filter(|id| !id.trim().is_empty()) {
            event.insert("id".to_string(), json!(id));
        }
        // They talk to each other: nobody writes it down and nobody else is told what they said, only that nobody got it.
        let is_for_nobody = from.is_none() && modality == "voice" && targets.is_empty() && !said.answered;
        if !is_for_nobody { let _ = self.append_or_update_desk_event(&event); }
        let dispatched = if is_for_nobody { Vec::new() } else if from.is_none() {
            for target in targets {
                self.device_sync().drop_older_speech(&self.canonical_turn_key(target), effective_turn_number);
            }
            self.tell_each(said, targets, effective_turn_number)
        } else if targets.is_empty() { Vec::new() } else {
            let mut among = said.from.and_then(|ai| self.may_know_what_it_says(ai)).unwrap_or_default();
            for key in self.room_keys(targets) {
                if !among.contains(&key) { among.push(key); }
            }
            self.tell_among_at(&words, targets, modality, said.wakes, &among, None, effective_turn_number)
        };
        let is_missed = |told: &Value| {
            told["mode"] == "setup_required"
                || told["mode"] == "inbox_only"
                || (told["mode"] == "live_ws_stream" && told["delivered"] == false)
        };
        let unreachable: Vec<&Value> = dispatched.iter().filter(|told| is_missed(told)).collect();
        let problem = match unreachable.first() {
            Some(told) => Some(self.why_not(told)),
            None => (targets.is_empty() && !said.answered).then(|| self.why_nobody_got_it()),
        };
        let missed = |who: &&String| unreachable.iter().any(|told| told["actor_id"] == who.as_str());
        let got_it: Vec<_> = targets.iter().filter(|who| !missed(who)).collect();
        let reached = if got_it.is_empty() { targets.iter().collect() } else { got_it };
        let mut told = json!({
            "delivered": unreachable.len() < targets.len(),
            "targets": reached,
            "target_count": reached.len(),
            "dispatched_count": dispatched.len(),
        });
        if let Some(problem) = problem {
            told["error"] = json!(problem);
        }
        let with = |more: Value| {
            let mut all = told.clone();
            all.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
            all
        };
        // A reply from xdive has no peer recipients. A failed delivery receipt
        // would tell the app to show "No AI is here yet" over the answer.
        if !said.answered || !targets.is_empty() {
            let mut receipt = with(json!({ "type": "room:message_delivered", "text": if is_for_nobody { "" } else { said.text }, "modality": modality, "broadcast": said.for_all }));
            if let Some(speaker) = event.get("speaker") { receipt["speaker"] = speaker.clone(); }
            self.broadcast_ws(&receipt);
        }
        with(json!({ "ok": true, "dispatched": dispatched, "engine": "rust" }))
    }

    fn tell_each(&self, said: &Said, targets: &[String], started_at_turn: u64) -> Vec<Value> {
        let when = Instant::now();
        let people = if said.room.is_empty() { targets } else { said.room };
        let keys = self.room_keys(people);
        let takers = self.room_keys(targets);
        let is_only_a_name = said.called_by_name && {
            let listed = self.list_actors(None);
            let rows = listed["actors"].as_array().map_or(&[][..], Vec::as_slice);
            is_only_names(said.text, targets.iter().filter_map(|id| crate::chats::who_is(rows, id)?["name"].as_str()))
        };
        let claimed = is_only_a_name && self.room().claim(&takers);
        let mut lines = vec![said.text.to_string(); targets.len()];
        if !targets.is_empty() && (people.len() > 1 || claimed) {
            let rules = crate::wake::load_default_rules();
            let listed = self.list_actors(None);
            let rows = listed["actors"].as_array().map_or(&[][..], Vec::as_slice);
            let names: Vec<_> = people.iter().map(|id| {
                let row = crate::chats::who_is(rows, id).unwrap_or(&Value::Null);
                let name = row["name"].as_str().unwrap_or(id);
                (name, crate::chats::introduced(name, "", &crate::chats::program_and_chat(row, &[]).1))
            }).collect();
            let room = self.room();
            for (key, line) in takers.iter().zip(&mut lines) {
                let mut others = Vec::new();
                let mut asked = Vec::new();
                for (other, (name, title)) in keys.iter().zip(&names).filter(|(other, _)| *other != key) {
                    if others.len() < 8 { others.push(title.clone()); }
                    if takers.contains(other) { asked.push(*name); }
                }
                let fill = |field: &str, slot: &str, value: String| rules[field].as_str().unwrap_or_default().replace(slot, &value);
                if names.len() > 9 { others.push(fill("more_in_room", "{count}", (names.len() - 9).to_string())); }
                let before = room.before(key);
                let ending = |field: &str| rules[field].as_str().unwrap_or_default().to_string();
                let values = std::collections::HashMap::from([
                    ("words".into(), said.text.to_string()), ("others".into(), others.join(", ")),
                    ("called".into(), if said.called_by_name { ending("called_by_name") } else { String::new() }),
                    ("ending".into(), if said.called_by_name { String::new() } else { ending("not_called") }),
                    ("asked".into(), if asked.is_empty() { String::new() } else { fill(if asked.len() == 1 { "asked_also" } else { "asked_too" }, "{names}", asked.join(", ")) }),
                    ("before".into(), if before.is_empty() { before } else { fill("said_before", "{lines}", before) }),
                ]);
                *line = crate::wake::interpolate_template(rules[if people.len() > 1 { "in_a_room" } else { "called_over" }].as_str().unwrap_or("{words}"), &values, true);
            }
        }
        if said.modality == "voice" {
            let line = self.words_for_ai(said.text, said.modality, said.speaker, false);
            self.said_in_room(&line, keys.clone(), when, said.called_by_name);
        }
        let mut dispatched = Vec::new();
        for ((target, key), line) in targets.iter().zip(takers).zip(lines) {
            // The AI can start answering as soon as it gets the line.
            let spoken = (said.modality == "voice").then(|| self.canonical_turn_key(target));
            let remembered = spoken.as_ref().and_then(|who| {
                let mut turns = self.spoken_turns.lock().unwrap_or_else(|e| e.into_inner());
                let previous = turns.get(who).copied();
                if previous.is_some_and(|turn_number| turn_number >= started_at_turn) { return None; }
                turns.insert(who.clone(), started_at_turn);
                Some((who, previous))
            });
            let told = self.tell_among_at(&line, std::slice::from_ref(target), said.modality, said.wakes, &keys, said.speaker, started_at_turn);
            if !told.iter().any(is_missed) {
                self.told_in_room(key, when);
            } else if let Some((who, previous)) = remembered {
                let mut turns = self.spoken_turns.lock().unwrap_or_else(|e| e.into_inner());
                if turns.get(who) == Some(&started_at_turn) {
                    if let Some(previous) = previous { turns.insert(who.clone(), previous); } else { turns.remove(who); }
                }
            }
            dispatched.extend(told);
        }
        dispatched
    }

    /// What somebody who is here is called.
    pub(crate) fn called(&self, who: &str) -> Option<String> {
        crate::chats::who_is(self.list_actors(None)["actors"].as_array()?, who)?["name"].as_str().map(String::from)
    }

    /// These words were on their way to an AI that can't be reached after all. The person reads it where they always do. Back comes why.
    pub(crate) fn tell_it_was_missed(&self, told: &Value, words: &str) -> String {
        let why = self.why_not(told);
        self.broadcast_ws(&json!({
            "type": "room:message_delivered", "text": words, "modality": "voice", "broadcast": false, "delivered": false,
            "targets": [told["actor_id"]], "target_count": 1, "dispatched_count": 1, "error": why,
        }));
        why
    }

    /// Why an AI can't get a line, in plain words.
    pub(crate) fn why_not(&self, told: &Value) -> String {
        if told["mode"] == "skipped_kicked" { return crate::hub_ops::KICKED_REFUSAL_ERROR.to_string(); }
        let who = self.called(told["actor_id"].as_str().unwrap_or("")).unwrap_or_else(|| "This AI".to_string());
        // It is connected, and its words wait for it, whatever kept xDive from waking it.
        if told["mode"] == "inbox_only" {
            return format!("{who} didn't get this yet: xDive can't wake it. It hears it the next time it listens.");
        }
        match told["reason"].as_str() {
            Some("replies_elsewhere") => format!("{who} can only talk on your Mac, so go back there or ask somebody else."),
            Some("binary_not_found") => format!("{who} didn't get this: its command isn't on this computer."),
            Some("no_command") => format!("{who} didn't get this: it has no command to run."),
            _ => format!("{who} didn't get this: its voice server isn't connected."),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::ServiceConfig;

    #[test]
    fn a_spoken_line_reaches_whom_it_was_said_to() {
        let dir = std::env::temp_dir().join(format!("xdive-said-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let mut config = ServiceConfig::default();
        config.enable_native_engines = false;
        config.http_port = 0;
        config.auto_approve_rules_path = dir.join("auto-approve-rules.json");
        let state = ServiceState::new(config);
        let comes = |id: &str, name: &str| state.register_present(id, json!({ "name": name }).as_object().unwrap()).unwrap();
        let reaches = |named: &[&str], mode: &str| {
            let (whom, for_somebody) = state.whom_it_reaches(&named.iter().map(|who| who.to_string()).collect::<Vec<_>>(), &state.capture_mode(mode));
            let said = Said { speaker: None, called_by_name: false, room: &[], text: "What did you find?", modality: "voice", from: None, event_id: None, for_all: false, wakes: false, answered: false };
            let told = state.hand_over(&said, &whom);
            (whom.join(" "), for_somebody, told["error"].as_str().unwrap_or("").to_string())
        };
        let nobody = |why: &str| (String::new(), false, format!("Nobody got that. {why}"));
        assert_eq!(reaches(&[], "turn_talk"), nobody("No AI is here yet."));
        comes("bot-one", "One");
        comes("bot-two", "Two");
        assert_eq!(reaches(&[], "turn_talk"), nobody("Say a name, or click somebody."), "it wakes nobody who takes turns");
        assert_eq!(reaches(&[], "turn_dictate"), ("bot-one bot-two".to_string(), false, String::new()), "they pressed for it");
        assert_eq!(reaches(&["bot-two"], "turn_talk"), ("bot-two".to_string(), true, String::new()));
        state.set_targeted_actors(json!({ "actor_ids": ["bot-one"] }).as_object().unwrap()).unwrap();
        assert_eq!(reaches(&[], "turn_talk"), ("bot-one".to_string(), true, String::new()));
        assert_eq!(reaches(&["bot-one"], "live_duplex").0, "", "that way is only for AIs that listen all the time");
        // Whoever was chosen and goes, whoever is gone already, and a group nobody is in, never become everybody.
        let choose = |ask: Value| state.set_targeted_actors(ask.as_object().unwrap()).unwrap()["targeted_actor_ids"].clone();
        let reaches_nobody = || ["turn_talk", "turn_dictate"].map(|mode| reaches(&[], mode)) == [(); 2].map(|_| (String::new(), true, nobody("Say a name, or click somebody.").2));
        state.kick_actor(json!({ "actor_id": "bot-one" }).as_object().unwrap());
        assert!(reaches_nobody(), "the only one chosen went");
        assert_eq!(choose(json!({ "actor_ids": [] })), json!([]));
        assert_eq!(reaches(&[], "turn_dictate").0, "bot-two", "an empty choice is everybody");
        for gone in [json!({ "actor_ids": ["bot-one"] }), json!({ "actor_ids": [], "nobody": true })] {
            assert_eq!(choose(gone), json!([NOBODY]));
            assert!(reaches_nobody());
        }
        // Somebody is chosen and here, and nothing can wake them: their words wait, and that is said.
        let said = Said { speaker: None, called_by_name: false, room: &[], text: "What did you find?", modality: "voice", from: None, event_id: None, for_all: false, wakes: true, answered: false };
        let told = state.hand_over(&said, &["bot-two".to_string()]);
        assert_eq!((&told["delivered"], &told["error"]), (&json!(false), &json!("Two didn't get this yet: xDive can't wake it. It hears it the next time it listens.")));
        // An AI app whose own command isn't on this computer hears it then, too. An AI that is only a command never does.
        let why = |mode: &str| state.why_not(&json!({ "actor_id": "bot-two", "mode": mode, "reason": "binary_not_found" }));
        assert_eq!(json!(why("inbox_only")), told["error"]);
        assert_eq!(why("setup_required"), "Two didn't get this: its command isn't on this computer.");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn failed_live_ws_stream_receipt_counts_as_missed_in_hand_over() {
        use crate::voice::clause_fsm::TurnCancelToken;
        use crate::voice::session_ws::realtime::{
            AudioChunk, CredentialProvider, LiveToolSpec, RealtimeEventReceiver,
            RealtimeTransport, TransportAdapterDescriptor, TransportCatalog, TransportError,
            VideoFrame,
        };
        use crate::voice::session_ws::LiveTransportSlot;
        use std::sync::Arc;
        use std::time::Duration;

        struct FailingSendTextTransport(TransportAdapterDescriptor);
        impl RealtimeTransport for FailingSendTextTransport {
            fn adapter_id(&self) -> &str { &self.0.id }
            fn descriptor(&self) -> &TransportAdapterDescriptor { &self.0 }
            fn connect(
                &self, _: &str, _: &[LiveToolSpec], _: Arc<dyn CredentialProvider>, _: TurnCancelToken,
            ) -> Result<RealtimeEventReceiver, TransportError> {
                Err(TransportError::transient("E_CLOSED", "closed", "reconnect"))
            }
            fn wait_for_audio_space(&self, _: Duration) -> bool { false }
            fn try_send_audio(&self, _: AudioChunk) -> Result<(), TransportError> {
                Err(TransportError::transient("E_CLOSED", "closed", "reconnect"))
            }
            fn offer_frame(&self, _: VideoFrame) -> bool { false }
            fn send_text(&self, _: &str) -> Result<(), TransportError> {
                Err(TransportError::transient("E_NOT_CONNECTED", "transport closed", "reconnect"))
            }
            fn send_tool_result(&self, _: &str, _: &str, _: &Value, _: bool) -> Result<(), TransportError> {
                Err(TransportError::transient("E_CLOSED", "closed", "reconnect"))
            }
            fn cancel_response(&self, _: &str) -> Result<(), TransportError> { Ok(()) }
            fn close(&self, _: u16, _: &str) {}
            fn is_connected(&self) -> bool { false }
        }

        let dir = std::env::temp_dir().join(format!(
            "xdive-said-ws-fail-{}-{}",
            std::process::id(),
            crate::state::now_unix_ms()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let cfg = ServiceConfig {
            enable_native_engines: false,
            http_port: 0,
            auto_approve_rules_path: dir.join("auto-approve-rules.json"),
            socket_path: dir.join("control.sock"),
            ..Default::default()
        };
        let state = ServiceState::new(cfg);
        let mut req = Map::new();
        req.insert("name".into(), json!("StreamPeer"));
        req.insert("harness_kind".into(), json!("stream"));
        req.insert("adapter_id".into(), json!("gpt_live"));
        req.insert("capabilities".into(), json!(["realtime_stream"]));
        let peer_id = state.spawn_peer(&req).unwrap()["peer"]["id"]
            .as_str()
            .unwrap()
            .to_string();
        let mut desc = TransportCatalog::fallback_default()
            .adapters
            .remove("cascaded_duplex")
            .unwrap();
        desc.id = "gpt_live".into();
        desc.session_policy.supports_text_turns = true;
        let transport: Arc<dyn RealtimeTransport> = Arc::new(FailingSendTextTransport(desc));
        {
            let mut streams = state.peer_streams().lock().unwrap();
            streams
                .entry(peer_id.clone())
                .or_insert_with(LiveTransportSlot::new)
                .start_live_owned(transport, TurnCancelToken::new(), Some("s1".into()));
        }
        let said = Said {
            speaker: None,
            called_by_name: true,
            room: std::slice::from_ref(&peer_id),
            text: "Hello closed stream",
            modality: "voice",
            from: None,
            event_id: None,
            for_all: false,
            wakes: true,
            answered: false,
        };
        let told = state.hand_over(&said, std::slice::from_ref(&peer_id));
        assert_eq!(told["dispatched"][0]["mode"], "live_ws_stream");
        assert_eq!(told["dispatched"][0]["delivered"], false);
        assert_eq!(told["delivered"], false, "failed live_ws_stream MUST count as missed: {told:?}");
        assert!(
            told["error"].as_str().is_some_and(|e| !e.is_empty()),
            "failed live_ws_stream MUST surface plain-English error: {told:?}"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }
}
