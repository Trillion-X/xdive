//! What somebody says to AIs, typed or spoken, takes one road. Here it is written into the room and handed to each AI it is for, and
//! when one of them can't get it, that is said in plain words.

use crate::hub_ops::NOBODY;
use crate::state::DaemonState;
use serde_json::{json, Map, Value};

/// One line, and how it came.
pub struct Said<'a> {
    pub text: &'a str,
    pub modality: &'a str,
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

impl DaemonState {
    /// Whom a spoken line reaches, and whether it was meant for somebody: those it was said to, or else those the person has chosen. With
    /// neither, it is for everybody who is here. `row` is how they were heard. A way for AIs that listen all the time reaches only those, and
    /// so does every line said hands free to nobody in particular: it never wakes an AI that takes turns.
    pub fn whom_it_reaches(&self, said_to: &[String], row: &Value) -> (Vec<String>, bool) {
        if let Some(ids) = self.call_targets(said_to) { return (ids, true); }
        let meant = if said_to.is_empty() { self.targeted_actor_ids_snapshot() } else { said_to.to_vec() };
        let for_somebody = !meant.is_empty();
        let mut reaches = if for_somebody { meant } else { self.collect_broadcast_actor_targets(None) };
        reaches.retain(|who| who != NOBODY);
        if row["route_only_to_live_stream_capable"] == true || (row["vad_auto_endpoint"] == true && !for_somebody) {
            reaches.retain(|who| self.peer_supports_live_stream(who));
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

    /// Tells the person that nobody got this line, right where they would see who did.
    pub fn nobody_got(&self, text: &str) {
        let why = self.why_nobody_got_it();
        self.broadcast_ws(&json!({ "type": "room:message_delivered", "text": text, "modality": "voice", "delivered": false, "targets": [], "target_count": 0, "error": why }));
    }

    fn why_nobody_got_it(&self) -> String {
        let somebody_is_here = self.list_actors(None)["actors"].as_array().is_some_and(|rows| !rows.is_empty());
        format!("Nobody got that. {}", if somebody_is_here { "Click who you want to talk to." } else { "No AI is here yet." })
    }

    /// Hands a line to these AIs. Back comes who got it, and why somebody didn't. An AI's kind decides when it gets the words, never whether.
    pub fn hand_over(&self, said: &Said, targets: &[String]) -> Value {
        if !crate::surfaces_party::is_an_ai(said.from) {
            if let Some(receipt)=self.leave_call_message(said.text){return receipt}
        }
        if said.from.is_none() && said.modality=="voice" {
            if let Some(receipt)=self.answer_turn(said.event_id,said.text) {return receipt}
        }
        // What an AI sends stands under its name, and reaches the others as its words, not as the person's.
        let from = said.from.filter(|_| crate::surfaces_party::is_an_ai(said.from)).map(|ai| self.who(ai).map_or_else(|| "Another AI".to_string(), |who| who.call_name));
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
        if let Some(id) = said.event_id.filter(|id| !id.trim().is_empty()) {
            event.insert("id".to_string(), json!(id));
        }
        let scope = self.call_targets(targets);
        let private = scope.is_some();
        let targets = if targets.is_empty() { targets } else { scope.as_deref().unwrap_or(targets) };
        if !private { let _ = self.append_or_update_desk_event(&event); }
        let dispatched = if targets.is_empty() { Vec::new() } else { self.tell(&words, targets, said.wakes.then_some(modality)) };
        let unreachable: Vec<&Value> = dispatched.iter().filter(|told| told["mode"] == "setup_required" || told["mode"] == "inbox_only").collect();
        let problem = match unreachable.first() {
            Some(told) => Some(self.why_not(told)),
            None => (targets.is_empty() && !said.answered).then(|| self.why_nobody_got_it()),
        };
        let mut told = json!({
            "delivered": unreachable.len() < targets.len(),
            "targets": targets,
            "target_count": targets.len(),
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
        if private && told["delivered"]==true {self.record_call_delivery(targets);}
        self.broadcast_ws(&with(json!({ "type": "room:message_delivered", "text": (!private).then_some(said.text), "modality": modality, "broadcast": said.for_all && !private })));
        with(json!({ "ok": true, "dispatched": dispatched, "engine": "rust" }))
    }

    /// What somebody who is here is called.
    pub(crate) fn called(&self, who: &str) -> Option<String> {
        crate::chats::who_is(self.list_actors(None)["actors"].as_array()?, who)?["name"].as_str().map(String::from)
    }

    /// Why an AI can't get a line, in plain words.
    fn why_not(&self, told: &Value) -> String {
        let who = self.called(told["actor_id"].as_str().unwrap_or("")).unwrap_or_else(|| "This AI".to_string());
        // It is connected, and its words wait for it, whatever kept xDive from waking it.
        if told["mode"] == "inbox_only" {
            return format!("{who} didn't get this yet: xDive can't wake it. It hears it the next time it listens.");
        }
        match told["reason"].as_str() {
            Some("binary_not_found") => format!("{who} didn't get this: its command isn't on this computer."),
            Some("no_command") => format!("{who} didn't get this: it has no command to run."),
            _ => format!("{who} didn't get this: its voice server isn't connected."),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::DaemonConfig;

    #[test]
    fn a_spoken_line_reaches_whom_it_was_said_to() {
        let dir = std::env::temp_dir().join(format!("xdive-said-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let mut config = DaemonConfig::default();
        config.enable_native_engines = false;
        config.http_port = 0;
        config.auto_approve_rules_path = dir.join("auto-approve-rules.json");
        let state = DaemonState::new(config);
        let comes = |id: &str, name: &str| state.register_present(id, json!({ "name": name }).as_object().unwrap()).unwrap();
        let reaches = |named: &[&str], mode: &str| {
            let (whom, for_somebody) = state.whom_it_reaches(&named.iter().map(|who| who.to_string()).collect::<Vec<_>>(), &state.capture_mode(mode));
            let said = Said { text: "What did you find?", modality: "voice", from: None, event_id: None, for_all: false, wakes: false, answered: false };
            let told = state.hand_over(&said, &whom);
            (whom.join(" "), for_somebody, told["error"].as_str().unwrap_or("").to_string())
        };
        let nobody = |why: &str| (String::new(), false, format!("Nobody got that. {why}"));
        assert_eq!(reaches(&[], "turn_talk"), nobody("No AI is here yet."));
        comes("bot-one", "One");
        comes("bot-two", "Two");
        assert_eq!(reaches(&[], "turn_talk"), nobody("Click who you want to talk to."), "it wakes nobody who takes turns");
        assert_eq!(reaches(&[], "turn_dictate"), ("bot-one bot-two".to_string(), false, String::new()), "they pressed for it");
        assert_eq!(reaches(&["bot-two"], "turn_talk"), ("bot-two".to_string(), true, String::new()));
        state.set_targeted_actors(json!({ "actor_ids": ["bot-one"] }).as_object().unwrap()).unwrap();
        assert_eq!(reaches(&[], "turn_talk"), ("bot-one".to_string(), true, String::new()));
        assert_eq!(reaches(&["bot-one"], "live_duplex").0, "", "that way is only for AIs that listen all the time");
        // Whoever was chosen and goes, whoever is gone already, and a group nobody is in, never become everybody.
        let choose = |ask: Value| state.set_targeted_actors(ask.as_object().unwrap()).unwrap()["targeted_actor_ids"].clone();
        let reaches_nobody = || ["turn_talk", "turn_dictate"].map(|mode| reaches(&[], mode)) == [(); 2].map(|_| (String::new(), true, nobody("Click who you want to talk to.").2));
        state.kick_actor(json!({ "actor_id": "bot-one" }).as_object().unwrap());
        assert!(reaches_nobody(), "the only one chosen went");
        assert_eq!(choose(json!({ "actor_ids": [] })), json!([]));
        assert_eq!(reaches(&[], "turn_dictate").0, "bot-two", "an empty choice is everybody");
        for gone in [json!({ "actor_ids": ["bot-one"] }), json!({ "actor_ids": [], "nobody": true })] {
            assert_eq!(choose(gone), json!([NOBODY]));
            assert!(reaches_nobody());
        }
        // Somebody is chosen and here, and nothing can wake them: their words wait, and that is said.
        let said = Said { text: "What did you find?", modality: "voice", from: None, event_id: None, for_all: false, wakes: true, answered: false };
        let told = state.hand_over(&said, &["bot-two".to_string()]);
        assert_eq!((&told["delivered"], &told["error"]), (&json!(false), &json!("Two didn't get this yet: xDive can't wake it. It hears it the next time it listens.")));
        // An AI app whose own command isn't on this computer hears it then, too. An AI that is only a command never does.
        let why = |mode: &str| state.why_not(&json!({ "actor_id": "bot-two", "mode": mode, "reason": "binary_not_found" }));
        assert_eq!(json!(why("inbox_only")), told["error"]);
        assert_eq!(why("setup_required"), "Two didn't get this: its command isn't on this computer.");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
