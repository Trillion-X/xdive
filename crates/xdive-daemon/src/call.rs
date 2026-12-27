//! A voice visit belongs to one room. Discovery, group display and an open
//! microphone never grant membership. The existing turn history owns delivery.
use crate::{
    hub_ops::NOBODY,
    state::{DaemonError, DaemonState},
};
use serde_json::{json, Map, Value};
use std::time::Instant;

#[derive(Default, Clone, Debug, PartialEq)]
pub(crate) struct Visit {
    pub room: String,
    pub members: Vec<String>,
    pub held: Option<Vec<String>>,
    pub prior: Vec<String>,
    pub private: bool,
    pub automatic: bool,
}

pub(crate) struct Consent {
    pub decision: String,
    pub actor: String,
    pub room: String,
    pub request: Value,
    pub until: Instant,
}

pub(crate) struct Question {
    pub id: u64,
    pub asker: String,
    pub before: Vec<String>,
    pub until: Instant,
    pub waiting: bool,
    pub confirmed: bool,
    pub early: Option<String>,
}

#[derive(Default)]
pub(crate) struct Line {
    pub visit: Visit,
    pub consent: Option<Consent>,
    pub deadline: Option<Instant>,
    pub last_delivery: Vec<String>,
    pub message: Option<(String, Vec<String>, String)>,
    pub speakers: Vec<String>,
    pub activity: std::collections::BTreeMap<String, String>,
    pub pickup: Option<String>,
    pub updates: u64,
    pub named: Vec<String>,
    pub named_at: Option<Instant>,
    pub left: Vec<String>,
    pub ringing: Vec<String>,
    pub question: Option<Question>,
    pub finals: std::collections::VecDeque<String>,
    pub revision: u64,
    pub undo: Option<(Visit, Vec<String>)>,
    pub changed: Option<Instant>,
}

fn invalid(words: &str) -> DaemonError {
    DaemonError::BadRequest(words.into())
}
pub(crate) fn explicit(mut ids: Vec<String>) -> Vec<String> {
    if ids.is_empty() {
        ids.push(NOBODY.into())
    }
    ids
}

impl Line {
    pub fn view(&self, targets: &[String]) -> Value {
        let v = &self.visit;
        let to: Vec<_> = targets.iter().filter(|id| v.members.contains(id)).collect();
        json!({"ok":true,"type":"call:updated","sequence":self.revision+self.updates,"revision":self.revision,
            "automatic":v.automatic,"named":self.named,"left":self.left,"ringing":self.ringing,
            "message_for":self.message.as_ref().map(|m|&m.0),"speakers":self.speakers,"last_delivery":self.last_delivery,"activity":self.activity,"pickup":self.pickup,"room":v.room,
            "asking":self.question.as_ref().map(|q| &q.asker),"members":v.members,"recipients":to,"held":v.held.is_some(),"can_undo":self.undo.is_some()})
    }

    pub fn edit(
        &mut self,
        room: &str,
        action: &str,
        ids: Vec<String>,
        targets: &[String],
        available: &[String],
    ) -> Result<Vec<String>, DaemonError> {
        let mut visit = self.visit.clone();
        let mut to = targets.to_vec();
        let previous = (visit.clone(), to.clone());
        if !visit.members.is_empty() && visit.room != room && action != "hangup" {
            return Err(invalid("End the other room’s call first."));
        }
        let known = |id: &String| available.contains(id);
        if matches!(action, "call" | "add" | "transfer" | "group")
            && (ids.is_empty() || !ids.iter().all(known))
        {
            return Err(invalid("Choose somebody in this room."));
        }
        if visit.members.is_empty() && !matches!(action, "call" | "group" | "add" | "undo") {
            return Err(invalid("There is no call."));
        }
        match action {
            "call" | "group" | "transfer" | "add" => {
                if visit.members.is_empty() {
                    visit.room = room.into();
                    visit.prior = to.clone();
                    to.clear()
                }
                if action != "add" {
                    visit.private = false;
                    visit.members.clear();
                    to.clear()
                }
                to.retain(|i| i != NOBODY);
                for id in ids {
                    if !visit.members.contains(&id) {
                        visit.members.push(id.clone())
                    }
                    if !to.contains(&id) {
                        to.push(id)
                    }
                }
                visit.held = None;
            }
            "remove" | "only" | "toggle" => {
                if ids.is_empty() || !ids.iter().all(|i| visit.members.contains(i)) {
                    return Err(invalid("That participant is no longer on the call."));
                }
                if action == "remove" {
                    visit.members.retain(|i| !ids.contains(i));
                    to.retain(|i| !ids.contains(i));
                    if let Some(held) = &mut visit.held {
                        held.retain(|i| !ids.contains(i))
                    }
                } else {
                    if visit.held.is_some() {
                        return Err(invalid("Resume the call first."));
                    }
                    visit.private = true;
                    if action == "only" {
                        to = ids
                    } else {
                        to.retain(|i| i != NOBODY);
                        for id in ids {
                            if to.contains(&id) {
                                to.retain(|i| i != &id)
                            } else {
                                to.push(id)
                            }
                        }
                    }
                }
                to = explicit(to);
            }
            "all" if visit.held.is_none() => {
                visit.private = false;
                to = visit.members.clone()
            }
            "hold" if visit.held.is_none() => {
                visit.held = Some(to);
                to = explicit(vec![])
            }
            "resume" if visit.held.is_some() => to = explicit(visit.held.take().unwrap()),
            "hangup" => visit.members.clear(),
            "undo" => {
                (visit, to) = self
                    .undo
                    .clone()
                    .ok_or_else(|| invalid("There is no call change to undo."))?;
                if (!visit.members.is_empty() && visit.room != room)
                    || !visit.members.iter().all(known)
                    || to.iter().any(|id| id != NOBODY && !known(id))
                {
                    return Err(invalid("The participants changed. Choose again."));
                }
            }
            _ => return Err(invalid("That action is unavailable.")),
        }
        if visit.members.is_empty() && action != "undo" {
            to = visit.prior.clone();
            if !to.is_empty() {
                to = explicit(to.into_iter().filter(known).collect())
            }
            visit = Visit::default();
        }
        if visit != self.visit || to != targets {
            self.visit = visit;
            self.undo = (action != "undo").then_some(previous);
            self.changed = Some(Instant::now());
            self.revision += 1;
        }
        Ok(to)
    }
}

impl DaemonState {
    pub fn call_op(
        &self,
        req: &Map<String, Value>,
        client: Option<&str>,
    ) -> Result<Value, DaemonError> {
        let rules = self.call_rules();
        let ai = crate::surfaces_party::is_an_ai(client);
        let spoken;
        let req = if req.get("action") == Some(&json!("spoken")) {
            if ai {
                return Err(DaemonError::Forbidden(
                    "Only the person can give a spoken command.".into(),
                ));
            }
            spoken = crate::call_words::parse(
                &rules,
                req.get("text").and_then(Value::as_str).unwrap_or(""),
            )
            .ok_or_else(|| invalid("Say a direct call request."))?;
            spoken.as_object().unwrap()
        } else {
            req
        };
        let action = req
            .get("action")
            .and_then(Value::as_str)
            .unwrap_or("status");
        if action == "auto" {
            if ai {
                return Err(DaemonError::Forbidden(
                    "Only the person can change automatic pickup.".into(),
                ));
            }
            let enabled = req
                .get("enabled")
                .and_then(Value::as_bool)
                .ok_or_else(|| invalid("Choose on or off."))?;
            return self.set_auto_pickup(enabled);
        }
        let snapshot = self.call_snapshot();
        if action == "status" {
            let mut status = snapshot;
            if ai {
                status.as_object_mut().unwrap().remove("auto_pickup");
                status.as_object_mut().unwrap().remove("away_until");
            }
            return Ok(status);
        }
        if action == "addressed"
            && (ai || snapshot["auto_pickup"] != true || snapshot["members"] != json!([]))
        {
            return Err(DaemonError::Forbidden(
                "Automatic pickup is off or a call is active.".into(),
            ));
        }
        let room = self.surfaces_party().active_room_id();
        let mut actors = self.listening_actors(Some(json!({"room_id":room}).as_object().unwrap()));
        for row in &mut actors {
            if let Some(id) = row["id"].as_str() {
                if self.mailbox_state(Some(id))["in_flight"] == true
                    || snapshot["activity"][id] == "working"
                {
                    row["busy"] = json!(true)
                }
            }
        }
        let mut ids = self.call_names(req, &actors, &rules)?;
        for id in &mut ids {
            if let Some(row) = actors.iter().find(|row| {
                row["canonical_key"] == *id
                    || row["connections"]
                        .as_array()
                        .is_some_and(|connections| connections.iter().any(|key| key == id.as_str()))
            }) {
                if let Some(current) = row["id"].as_str() {
                    *id = current.to_string();
                }
            }
        }
        let mut seen = std::collections::HashSet::new();
        ids.retain(|id| seen.insert(id.clone()));
        let available = actors
            .iter()
            .filter(|a| a["present"] != 0 || a["held"] == true)
            .filter_map(|a| a["id"].as_str().map(String::from))
            .collect::<Vec<_>>();
        let revision = req
            .get("revision")
            .and_then(Value::as_u64)
            .unwrap_or(snapshot["revision"].as_u64().unwrap());
        if snapshot["revision"] != revision {
            return Err(invalid("The call changed. Choose again."));
        }
        if action == "clip" || action == "stop" || action == "asset" {
            return self.call_media(action, req, client, &snapshot, &rules);
        }
        if !ai
            && action == "call"
            && ids.len() == 1
            && !available.contains(&ids[0])
            && actors.iter().any(|r| r["id"] == ids[0])
            && !self.is_actor_kicked(&ids[0])
        {
            let words = req
                .get("message")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty());
            if let Some(message) = words {
                self.enqueue_heard_line(message, &ids);
            } else {
                self.wait_for_message(&ids[0], revision)?;
            }
            let reason = if words.is_some() {
                "They're away. Your message is waiting."
            } else {
                "They're away. Leave a message."
            };
            self.call_notice(reason);
            return Ok(
                json!({"ok":true,"unavailable":true,"queued":words.is_some(),"words":reason}),
            );
        }
        let focus = req.get("focus").and_then(Value::as_str);
        if ai {
            let actor = client.unwrap();
            let connected = actors.iter().find(|a| {
                a["id"] == actor
                    || a["connections"]
                        .as_array()
                        .is_some_and(|c| c.iter().any(|id| id == actor))
            });
            let Some(me) = connected.filter(|r| r["present"] != 0) else {
                return Err(DaemonError::Forbidden("Use a connected chat.".into()));
            };
            if action == "return" && snapshot["members"] == json!([me["id"]]) {
                return self.edit_call(
                    &room,
                    "hangup",
                    vec![],
                    Some(revision),
                    &available,
                    None,
                    false,
                );
            }
            if !matches!(
                action,
                "call"
                    | "group"
                    | "add"
                    | "remove"
                    | "only"
                    | "all"
                    | "transfer"
                    | "hold"
                    | "resume"
                    | "hangup"
            ) || !ids.iter().all(|i| available.contains(i))
                || focus.is_some()
            {
                return Err(invalid("Choose an action and participants in this room."));
            }
            let names = ids
                .iter()
                .filter_map(|id| {
                    actors
                        .iter()
                        .find(|r| r["id"] == *id)
                        .map(|r| format!("{} ({id})", r["name"].as_str().unwrap_or(id)))
                })
                .collect::<Vec<_>>()
                .join(", ");
            let args = json!({"action":action,"ids":ids,"revision":revision});
            return self.ask_to_call(
                actor,
                &room,
                args,
                &format!("Allow {action} {names}?"),
                &rules,
            );
        }
        let pickup = ids
            .first()
            .and_then(|id| actors.iter().find(|r| r["id"] == *id));
        let named = req.contains_key("names") || action == "addressed";
        let view = self.edit_call(&room, action, ids, Some(revision), &available, focus, named)?;
        if matches!(action, "call" | "transfer" | "add" | "group" | "addressed")
            && view["revision"] != revision
        {
            if let Some(actor) = pickup {
                self.pick_up(actor, &rules, view["revision"].as_u64().unwrap());
                if let Some(text) = req
                    .get("topic")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    let said = crate::said::Said {
                        text,
                        modality: "voice",
                        from: None,
                        event_id: None,
                        for_all: false,
                        wakes: true,
                        answered: false,
                    };
                    if let Some(id) = actor["id"].as_str() {
                        self.hand_over(&said, &[id.to_string()]);
                    }
                }
            }
        }
        Ok(view)
    }
}
#[cfg(test)]
mod tests {
    use crate::{
        socket::dispatch_op,
        state::{DaemonConfig, DaemonState},
    };
    use serde_json::{json, Value};
    fn fixture(tag: &str) -> DaemonState {
        let root = std::env::temp_dir().join(format!("xdive-call-{}-{tag}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let state = DaemonState::new(DaemonConfig {
            enable_native_engines: false,
            http_port: 0,
            auto_approve_rules_path: root.join("rules.json"),
            ..Default::default()
        });
        for (id, name) in [("bot-a", "Juniper"), ("bot-b", "Sorrel"), ("bot-c", "Fern")] {
            state
                .register_present(id, json!({"name":name}).as_object().unwrap())
                .unwrap();
        }
        state
    }
    fn press(s: &DaemonState, action: &str, ids: &[&str]) -> Value {
        dispatch_op(
            s,
            "call",
            json!({"action":action,"ids":ids}).as_object().unwrap(),
            Some("person"),
            None,
        )
        .unwrap()
    }
    #[test]
    fn discovery_is_not_admission() {
        let s = fixture("membership");
        assert_eq!(press(&s, "status", &[])["members"], json!([]));
        let call = press(&s, "call", &["bot-a", "bot-b", "bot-a"]);
        assert_eq!(call["members"], json!(["bot-a", "bot-b"]));
        assert_eq!(press(&s, "remove", &["bot-a"])["members"], json!(["bot-b"]));
        assert_eq!(press(&s, "remove", &["bot-b"])["members"], json!([]));
        assert!(!s.is_actor_kicked("bot-b"));
    }
    #[test]
    fn untrusted_handoff_is_rejected() {
        let s = fixture("handoff");
        press(&s, "call", &["bot-a"]);
        press(&s, "add", &["bot-b"]);
        press(&s, "only", &["bot-a"]);
        dispatch_op(
            &s,
            "call",
            json!({"action":"answered","ids":["bot-b"]})
                .as_object()
                .unwrap(),
            Some("mcp_fake"),
            None,
        )
        .unwrap_err();
        assert_eq!(s.targeted_actor_ids_snapshot(), ["bot-a"]);
    }

    #[test]
    fn private_audio_and_final_never_fall_back() {
        let s = fixture("boundary");
        press(&s, "call", &["bot-a", "bot-b"]);
        press(&s, "only", &["bot-b"]);
        assert!(s
            .whom_it_reaches(&["bot-c".into()], &json!({}))
            .0
            .is_empty());
        let said = dispatch_op(
            &s,
            "actor_steer",
            json!({"text":"sample","invoke_bridge":false})
                .as_object()
                .unwrap(),
            Some("person"),
            None,
        )
        .unwrap();
        assert_eq!(said["targets"], json!(["bot-b"]));
        s.release_present("bot-b");
        assert!(s.whom_it_reaches(&[], &json!({})).0.is_empty());
        assert_eq!(s.call_snapshot()["members"], json!(["bot-a"]));
    }

    #[test]
    fn pcm_switch_and_revoke() {
        let s = fixture("pcm");
        press(&s, "call", &["bot-a", "bot-b"]);
        let old = s.call_epoch().0;
        press(&s, "only", &["bot-b"]);
        let current = s.call_epoch().0;
        let mut received = Vec::new();
        for sample in [11i16, 22, 33] {
            for id in ["bot-a", "bot-b", "bot-c"] {
                s.send_call_samples(current, id, || received.push((id, sample)));
                s.send_call_samples(old, id, || panic!("stale packet"));
            }
        }
        assert_eq!(received, [("bot-b", 11), ("bot-b", 22), ("bot-b", 33)]);
        s.release_present("bot-b");
        s.send_call_samples(current, "bot-b", || panic!("reused endpoint"));
    }

    #[test]
    fn questions_respect_new_selection_and_failed_playback() {
        let s = fixture("asks");
        press(&s, "group", &["bot-a", "bot-b"]);
        let q = s.begin_question("bot-b", 5.0).unwrap();
        assert!(s.begin_question("bot-a", 5.0).is_none());
        assert!(s.begin_question("bot-c", 5.0).is_none());
        s.answer_turn(Some("first"), "early");
        s.playback_result(q, false, 5.0);
        assert_eq!(s.targeted_actor_ids_snapshot(), ["bot-a", "bot-b"]);
        let nobody = || {
            s.voice_runtime()
                .hear(
                    &[s.answer_key("bot-b", q)],
                    std::time::Duration::ZERO,
                    || false,
                )
                .is_none()
        };
        assert!(nobody());
        let next = s.begin_question("bot-b", 5.0).unwrap();
        press(&s, "only", &["bot-a"]);
        s.playback_result(next, true, 5.0);
        assert!(s.begin_question("bot-b", 5.0).is_none());
        assert_eq!(s.targeted_actor_ids_snapshot(), ["bot-a"]);
        assert_eq!(
            s.answer_turn(Some("first"), "again").unwrap()["duplicate"],
            true
        );
    }

    #[test]
    fn one_request_one_change() {
        let s = fixture("request");
        s.register_present("mcp_test", json!({"name":"Aspen"}).as_object().unwrap())
            .unwrap();
        let ai = |args: Value| {
            dispatch_op(
                &s,
                "call",
                args.as_object().unwrap(),
                Some("mcp_test"),
                None,
            )
        };
        let args = json!({"action":"call","ids":["bot-b"],"user_asked":true});
        let proposal = ai(args.clone()).unwrap();
        assert_eq!(s.call_snapshot()["members"], json!([]));
        assert_eq!(proposal["pending"], true);
        let id = proposal["decision_id"].as_str().unwrap();
        assert!(s
            .decision_respond(id, "connect", None, Some("mcp_test"), None)
            .is_err());
        s.decision_respond(id, "connect", None, Some("person"), None)
            .unwrap();
        assert_eq!(s.call_snapshot()["members"], json!(["bot-b"]));
        let rev = s.call_snapshot()["revision"].clone();
        s.decision_respond(id, "connect", None, Some("person"), None)
            .unwrap();
        assert_eq!(s.call_snapshot()["revision"], rev);
        assert_eq!(press(&s, "undo", &[])["members"], json!([]));
        assert!(ai(json!({"action":"hangup","revision":rev})).is_err());
    }
    #[test]
    fn direct_words_only_and_private_return() {
        let s = fixture("names");
        s.set_targeted_actors(json!({"actor_ids":["bot-a"]}).as_object().unwrap())
            .unwrap();
        let words = |text: &str| {
            dispatch_op(
                &s,
                "call",
                json!({"action":"spoken","text":text}).as_object().unwrap(),
                Some("person"),
                None,
            )
        };
        assert!(words("they said get me Sorrel").is_err());
        assert_eq!(
            words("get me Sorrel").unwrap()["recipients"],
            json!(["bot-b"])
        );
        assert_eq!(
            words("bring Fern in too").unwrap()["recipients"],
            json!(["bot-b", "bot-c"])
        );
        assert_eq!(words("hold").unwrap()["recipients"], json!([]));
        assert_eq!(
            words("resume").unwrap()["recipients"],
            json!(["bot-b", "bot-c"])
        );
        words("hang up").unwrap();
        assert_eq!(s.targeted_actor_ids_snapshot(), ["bot-a"]);
    }

    #[test]
    fn speaker_discovery_and_last_receipt_are_independent() {
        let s = fixture("projection");
        let update = press(&s, "group", &["bot-a", "bot-b", "bot-c"]);
        assert_eq!(update["here"].as_array().unwrap().len(), 3);
        assert_eq!(update["speakers"], json!([]));
        press(&s, "only", &["bot-b"]);
        let mut wrong = 0;
        for n in 0..100 {
            let sent = dispatch_op(
                &s,
                "actor_steer",
                json!({"text":format!("sample {n}"),"invoke_bridge":false})
                    .as_object()
                    .unwrap(),
                Some("person"),
                None,
            )
            .unwrap();
            if sent["targets"] != json!(["bot-b"]) {
                wrong += 1;
            }
            for who in ["bot-a", "bot-b", "bot-c"] {
                let line = s.hear_line(Some(who), Some(who), std::time::Duration::ZERO, || false);
                if line.is_some() != (who == "bot-b") {
                    wrong += 1;
                }
            }
        }
        eprintln!("100 sentences, {wrong} routing errors");
        assert_eq!(wrong, 0);
        assert_eq!(
            press(&s, "only", &["bot-a"])["last_delivery"],
            json!(["bot-b"])
        );
    }
    #[test]
    fn team_subject_and_group() {
        let rules = json!({"teams":{"research":["a","b","c"]},"team_order":["free","topic","list"],"ignore":["the","guy","team"]});
        let actors = json!([{"id":"a","busy":true,"working_on":"weather"},{"id":"b","working_on":"trees"},{"id":"c","working_on":"weather"},{"id":"d","ephemeral_role":"engine"}]);
        let pick = |who, group| {
            crate::call_words::resolve(
                &rules,
                actors.as_array().unwrap(),
                &[],
                who,
                "weather",
                group,
            )
            .unwrap()
        };
        assert_eq!(pick("research", false), ["c"]);
        assert_eq!(pick("the engine guy", false), ["d"]);
        assert_eq!(pick("research team", true), ["c", "b", "a"]);
    }

    #[test]
    fn offline_and_short_excerpt() {
        let s = fixture("excerpt");
        s.set_targeted_actors(json!({"actor_ids":["bot-c"]}).as_object().unwrap())
            .unwrap();
        s.release_present("bot-a");
        let msg = dispatch_op(
            &s,
            "call",
            json!({"action":"call","ids":["bot-a"],"message":"sample for later"})
                .as_object()
                .unwrap(),
            Some("person"),
            None,
        )
        .unwrap();
        assert_eq!(msg["queued"], true);
        let line = |who| s.hear_line(Some(who), Some(who), std::time::Duration::ZERO, || false);
        assert_eq!(line("bot-a").unwrap().text, "sample for later");
        assert!(line("bot-c").is_none());
        assert_eq!(s.targeted_actor_ids_snapshot(), ["bot-c"]);
        press(&s, "call", &["bot-b"]);
        let clip = |duration| {
            dispatch_op(
                &s,
                "call",
                json!({"action":"clip","asset":"weather","start_ms":23000,"duration_ms":duration})
                    .as_object()
                    .unwrap(),
                Some("person"),
                None,
            )
        };
        assert!(clip(1000).is_err());
        std::fs::write(
            s.data_dir_resolved().join("calls.json"),
            json!({"assets":{"weather":"/example/short.mov"}}).to_string(),
        )
        .unwrap();
        assert_eq!(clip(80000).unwrap()["duration_ms"], 10000);
        assert!(clip(0).is_err());
        let events = s.subscribe_ws().1;
        press(&s, "stop", &[]);
        assert!(events.try_iter().any(|e| e.contains("call:stop")));
    }

    #[test]
    fn a_new_connection_cannot_inherit_an_old_private_route() {
        let s = fixture("gone");
        press(&s, "call", &["bot-a"]);
        s.release_present("bot-a");
        s.register_present("bot-a", json!({"name":"Juniper"}).as_object().unwrap())
            .unwrap();
        assert_eq!(s.call_snapshot()["members"], json!([]));
        let sent = dispatch_op(
            &s,
            "actor_steer",
            json!({"text":"secret","invoke_bridge":false})
                .as_object()
                .unwrap(),
            Some("person"),
            None,
        )
        .unwrap();
        assert_eq!(sent["targets"], json!([]));
    }

    #[test]
    fn automatic_pickup_is_owned_and_not_a_tool_claim() {
        let s = fixture("auto");
        let op =
            |who, args: Value| dispatch_op(&s, "call", args.as_object().unwrap(), Some(who), None);
        assert_eq!(s.call_snapshot()["auto_pickup"], false);
        assert!(op("mcp_fake", json!({"action":"auto","enabled":true})).is_err());
        assert_eq!(
            op("person", json!({"action":"auto","enabled":true})).unwrap()["auto_pickup"],
            true
        );
        assert!(op("mcp_fake", json!({"action":"noticed","ids":["bot-a"]})).is_err());
        assert_eq!(s.call_snapshot()["members"], json!([]));
        assert_eq!(
            op("person", json!({"action":"auto","enabled":false})).unwrap()["auto_pickup"],
            false
        );
    }

    #[test]
    fn stop_closes_only_an_automatic_call() {
        let s = fixture("stop");
        let op = |args: Value| s.call_op(args.as_object().unwrap(), Some("person"));
        op(json!({"action":"auto","enabled":true})).unwrap();
        let auto = op(json!({"action":"addressed","ids":["bot-b"]})).unwrap();
        op(json!({"action":"spoken","text":"Stop."})).unwrap();
        assert_eq!(s.call_snapshot()["members"], json!([]));
        press(&s, "call", &["bot-c"]);
        assert!(op(json!({"action":"hangup","revision":auto["revision"]})).is_err());
        press(&s, "stop", &[]);
        assert_eq!(s.call_snapshot()["members"], json!(["bot-c"]));
    }
    #[test]
    fn team_skips_away_and_passes_the_subject_to_the_one_who_picks_up() {
        let s = fixture("subject");
        s.release_present("bot-a");
        std::fs::write(
            s.data_dir_resolved().join("calls.json"),
            json!({"teams":{"research":["bot-a","bot-b"]}}).to_string(),
        )
        .unwrap();
        let result = s
            .call_op(
                json!({"action":"spoken","text":"Call research about snow."})
                    .as_object()
                    .unwrap(),
                None,
            )
            .unwrap();
        assert_eq!(result["members"], json!(["bot-b"]));
        assert_eq!(
            s.hear_line(
                Some("bot-b"),
                Some("bot-b"),
                std::time::Duration::ZERO,
                || false
            )
            .unwrap()
            .text,
            "snow"
        );
        assert!(s
            .hear_line(
                Some("bot-a"),
                Some("bot-a"),
                std::time::Duration::ZERO,
                || false
            )
            .is_none());
    }
    #[test]
    fn here_changes_without_admitting_a_new_listener() {
        let s = fixture("arrivals");
        let before = s.call_snapshot();
        s.register_present("bot-d", json!({"name":"Aster"}).as_object().unwrap())
            .unwrap();
        let after = s.call_snapshot();
        assert!(after["sequence"].as_u64() > before["sequence"].as_u64());
        assert_eq!(after["members"], json!([]));
        s.release_present("bot-d");
        assert!(!s.call_snapshot()["here"]
            .as_array()
            .unwrap()
            .contains(&json!("bot-d")));
    }

    #[test]
    fn direct_address_switches_an_active_call_but_mentions_do_not() {
        let s = fixture("address");
        press(&s, "call", &["bot-a"]);
        assert!(!s.notice_address("I saw Sorrel yesterday.", "a", &s.call_rules()));
        assert!(s.notice_address("Sorrel, check the rain.", "b", &s.call_rules()));
        assert_eq!(s.call_snapshot()["recipients"], json!(["bot-b"]));
        assert_eq!(s.call_snapshot()["named"], json!(["bot-b"]));
        assert!(s
            .hear_line(
                Some("bot-a"),
                Some("bot-a"),
                std::time::Duration::ZERO,
                || false
            )
            .is_none());
        press(&s, "hold", &[]);
        s.notice_address("Juniper, what time?", "c", &s.call_rules());
        assert_eq!(s.call_snapshot()["recipients"], json!([]));
    }

    #[test]
    fn a_timed_out_or_disconnected_question_cannot_get_the_next_turn() {
        let s = fixture("timeout");
        s.call_op(
            json!({"action":"group","ids":["bot-a","bot-b"],"focus":"bot-a"})
                .as_object()
                .unwrap(),
            None,
        )
        .unwrap();
        let q = s.begin_question("bot-b", 0.1).unwrap();
        s.playback_result(q, true, 0.1);
        std::thread::sleep(std::time::Duration::from_millis(115));
        assert!(s.answer_turn(Some("late"), "late").is_none());
        assert_eq!(s.targeted_actor_ids_snapshot(), ["bot-a"]);
        let q = s.begin_question("bot-b", 5.0).unwrap();
        s.release_present("bot-b");
        s.playback_result(q, true, 5.0);
        assert!(s.answer_turn(Some("after"), "after").is_none());
        assert_eq!(s.targeted_actor_ids_snapshot(), ["bot-a"]);
    }

    #[test]
    fn a_refused_change_cannot_cancel_a_waiting_message() {
        let s = fixture("message");
        s.release_present("bot-b");
        press(&s, "call", &["bot-b"]);
        assert!(s
            .call_op(
                json!({"action":"only","ids":["missing"]})
                    .as_object()
                    .unwrap(),
                None
            )
            .is_err());
        assert_eq!(s.call_snapshot()["message_for"], "bot-b");
    }

    #[test]
    fn a_new_selection_invalidates_undo_and_earlier_approval() {
        let s = fixture("undo");
        s.register_present("mcp_test", json!({"name":"Aspen"}).as_object().unwrap())
            .unwrap();
        press(&s, "call", &["bot-a"]);
        press(&s, "hangup", &[]);
        let proposal = s
            .call_op(
                json!({"action":"call","ids":["bot-b"]})
                    .as_object()
                    .unwrap(),
                Some("mcp_test"),
            )
            .unwrap();
        s.set_targeted_actors(json!({"actor_ids":["bot-c"]}).as_object().unwrap())
            .unwrap();
        let _ = s.decision_respond(
            proposal["decision_id"].as_str().unwrap(),
            "connect",
            None,
            Some("person"),
            None,
        );
        assert_eq!(s.targeted_actor_ids_snapshot(), ["bot-c"]);
        assert!(s
            .call_op(json!({"action":"undo"}).as_object().unwrap(), None)
            .is_err());
    }

    #[test]
    fn changing_rooms_cancels_message_and_question_claims() {
        let s = fixture("change-room");
        s.release_present("bot-a");
        press(&s, "call", &["bot-a"]);
        s.create_or_activate_room(json!({"id":"second","name":"Second"}).as_object().unwrap())
            .unwrap();
        assert!(s.call_snapshot()["message_for"].is_null());
        assert_eq!(s.call_targets(&[]), Some(Vec::new()));
    }
    #[test]
    fn stopping_a_question_releases_its_temporary_audience() {
        let s = fixture("stop-question");
        s.call_op(
            json!({"action":"group","ids":["bot-a","bot-b"],"focus":"bot-a"})
                .as_object()
                .unwrap(),
            None,
        )
        .unwrap();
        let q = s.begin_question("bot-b", 3.0).unwrap();
        press(&s, "stop", &[]);
        s.playback_result(q, true, 3.0);
        assert!(s.call_snapshot()["asking"].is_null());
        assert_eq!(s.targeted_actor_ids_snapshot(), ["bot-a"]);
    }

    #[test]
    fn shared_private_fixture_matches_the_daemon() {
        let s = fixture("contract");
        let expected: Value =
            serde_json::from_str(include_str!("../../../protocol/fixtures/call/private.json"))
                .unwrap();
        press(&s, "group", &["bot-a", "bot-b"]);
        let _ = s
            .call_op(
                json!({"action":"spoken","text":"Only Sorrel"})
                    .as_object()
                    .unwrap(),
                None,
            )
            .unwrap();
        s.speaking_on_call("bot-a", true);
        let got = s.call_snapshot();
        for key in [
            "room",
            "revision",
            "members",
            "recipients",
            "named",
            "speakers",
            "held",
            "can_undo",
        ] {
            assert_eq!(got[key], expected[key], "{key}");
        }
    }
}
