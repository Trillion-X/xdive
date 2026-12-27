//! A question temporarily narrows a visit. Keep early replies local until
//! playback succeeds. The next ordinary listen must never steal a waited reply.
use super::*;
use crate::call::Question;
use std::time::Duration;

impl InnerState {
    pub(super) fn bump_call(&mut self) {
        self.call.changed = Some(Instant::now());
        self.call.revision += 1;
    }
    pub(super) fn end_question(&mut self) -> Option<Question> {
        let question = self.call.question.take()?;
        self.choose(&question.before);
        self.bump_call();
        Some(question)
    }
}

impl DaemonState {
    pub(crate) fn begin_question(&self, actor: &str, wait: f64) -> Option<u64> {
        let mut g = self.inner.write().unwrap_or_else(|e| e.into_inner());
        let v = &g.call.visit;
        if g.call.message.is_some()
            || !v.members.iter().any(|id| id == actor)
            || v.held.is_some()
            || (v.private && !g.targeted_actor_ids.iter().any(|i| i == actor))
            || g.call.question.is_some()
        {
            return None;
        }
        g.bump_call();
        let id = g.call.revision;
        g.call.question = Some(Question {
            id,
            asker: actor.into(),
            before: g.targeted_actor_ids.clone(),
            until: Instant::now() + Duration::from_secs(60),
            waiting: wait > 0.0,
            confirmed: false,
            early: None,
        });
        g.choose(&[actor.to_string()]);
        drop(g);
        self.broadcast_ws(&self.call_snapshot());
        Some(id)
    }

    pub(crate) fn playback_result(&self, id: u64, ok: bool, wait: f64) {
        let mut g = self.inner.write().unwrap_or_else(|e| e.into_inner());
        let Some(q) = g.call.question.as_mut().filter(|q| q.id == id) else {
            return;
        };
        if ok {
            q.confirmed = true;
            q.until = Instant::now()
                + Duration::from_secs_f64(if wait > 0.0 {
                    wait.clamp(0.1, 60.0)
                } else {
                    30.0
                });
            if q.early.is_none() {
                return;
            }
        }
        let mut q = g.end_question().unwrap();
        drop(g);
        if let Some(text) = q.early.take().filter(|_| ok) {
            self.send_answer(&q, &text);
        }
        self.broadcast_ws(&self.call_snapshot());
    }

    pub(crate) fn expire_question(&self) {
        let mut g = self.inner.write().unwrap_or_else(|e| e.into_inner());
        if g.call
            .question
            .as_ref()
            .is_some_and(|q| q.until <= Instant::now())
        {
            g.end_question();
            drop(g);
            self.broadcast_ws(&self.call_snapshot());
        }
    }

    pub(crate) fn answer_turn(&self, event: Option<&str>, text: &str) -> Option<Value> {
        let mut g = self.inner.write().unwrap_or_else(|e| e.into_inner());
        if let Some(id) = event {
            if g.call.finals.iter().any(|i| i == id) {
                return Some(json!({"duplicate":true}));
            }
            if !g.call.visit.members.is_empty() {
                if g.call.finals.len() >= 128 {
                    g.call.finals.pop_front();
                }
                g.call.finals.push_back(id.into());
            }
        }
        if g.call.question.as_ref()?.until <= Instant::now() {
            g.end_question();
            drop(g);
            self.broadcast_ws(&self.call_snapshot());
            return None;
        }
        let q = g.call.question.as_mut()?;
        if !q.confirmed {
            if q.early.is_none() {
                q.early = Some(text.into())
            }
            return Some(json!({"pending":true}));
        }
        let q = g.end_question()?;
        drop(g);
        let receipt = self.send_answer(&q, text);
        self.broadcast_ws(&self.call_snapshot());
        Some(receipt)
    }

    pub(crate) fn answer_key(&self, actor: &str, id: u64) -> String {
        format!("answer:{id}:{}", self.line_key(actor, &mut None))
    }
    fn send_answer(&self, q: &Question, text: &str) -> Value {
        let ids = std::slice::from_ref(&q.asker);
        if q.waiting {
            self.voice_runtime()
                .enqueue_heard_line(text, &[self.answer_key(&q.asker, q.id)]);
        } else {
            self.tell(text, ids, Some("voice"));
        }
        let receipt = json!({"type":"room:message_delivered","targets":ids,"target_count":1,"delivered":true,"question_id":q.id});
        self.record_call_delivery(ids);
        self.broadcast_ws(&receipt);
        receipt
    }
}

impl DaemonState {
    pub(crate) fn ask_to_call(
        &self,
        actor: &str,
        room: &str,
        request: Value,
        title: &str,
        rules: &Value,
    ) -> Result<Value, DaemonError> {
        let decision = format!(
            "call-{}-{}",
            now_epoch_ms(),
            NEXT_ITEM_SEQ.fetch_add(1, Ordering::Relaxed)
        );
        {
            let mut g = self.inner.write().unwrap_or_else(|e| e.into_inner());
            if let Some(active) =
                g.call.consent.as_ref().filter(|a| {
                    a.until > Instant::now() && a.request["revision"] == g.call.revision
                })
            {
                if active.request != request || active.actor != actor {
                    return Err(DaemonError::Forbidden(
                        "Another call request is waiting.".into(),
                    ));
                }
                return Ok(json!({"pending":true,"decision_id":active.decision}));
            }
            g.call.consent = Some(crate::call::Consent {
                decision: decision.clone(),
                actor: actor.into(),
                room: room.into(),
                request,
                until: Instant::now()
                    + Duration::from_secs(
                        rules["approval_seconds"].as_u64().unwrap_or(30).min(120),
                    ),
            });
        }
        self.put_decision(
            json!({"decision_id":decision,"made_by":actor,"title":title,
            "choices":[{"id":"connect","label":"Allow once"},{"id":"dismiss","label":"Cancel"}]})
            .as_object()
            .unwrap(),
        )?;
        Ok(
            json!({"ok":true,"pending":true,"decision_id":decision,"words":"Waiting for the person to approve this change."}),
        )
    }
    pub(super) fn apply_call_choice(&self, id: &str, choice: &str) -> Option<Value> {
        let consent = {
            let mut g = self.inner.write().unwrap_or_else(|e| e.into_inner());
            g.call.consent.as_ref().filter(|c| c.decision == id)?;
            g.call.consent.take()?
        };
        if choice != "connect"
            || consent.until <= Instant::now()
            || self.surfaces_party().active_room_id() != consent.room
            || self.is_actor_kicked(&consent.actor)
        {
            return Some(json!({"executed":false}));
        }
        Some(
            match self.call_op(consent.request.as_object().unwrap(), None) {
                Ok(view) => json!({"executed":true,"call":view}),
                Err(e) => json!({"executed":false,"error":e.message()}),
            },
        )
    }
}

impl DaemonState {
    pub(crate) fn tick_call(&self) {
        self.expire_question();
        self.update_readout(|line| {
            if line
                .named_at
                .is_some_and(|when| when.elapsed() >= Duration::from_secs(3))
            {
                line.named.clear();
                line.named_at = None;
                return true;
            }
            false
        });
        let room = self.surfaces_party().active_room_id();
        let g = self.inner.read().unwrap_or_else(|e| e.into_inner());
        if g.call.visit.members.is_empty() && g.call.message.is_none() {
            return;
        }
        let expired = g.call.deadline.is_some_and(|until| Instant::now() >= until);
        let changed = g.call.message.as_ref().map_or(&g.call.visit.room, |m| &m.2) != &room;
        let revision = g.call.revision;
        drop(g);
        if changed {
            let mut g = self.inner.write().unwrap_or_else(|e| e.into_inner());
            if g.call.revision != revision {
                return;
            }
            g.call.left = std::mem::take(&mut g.call.visit.members);
            g.call.visit = Default::default();
            g.call.ringing.clear();
            g.call.named.clear();
            g.call.message = None;
            g.call.deadline = None;
            g.call.question = None;
            g.call.consent = None;
            g.call.undo = None;
            g.call.last_delivery.clear();
            g.call.speakers.clear();
            g.call.pickup = None;
            g.choose(&crate::call::explicit(vec![]));
            g.bump_call();
            drop(g);
            self.broadcast_ws(&self.call_snapshot());
        } else if expired {
            let _ = self.call_op(
                json!({"action":"hangup","revision":revision})
                    .as_object()
                    .unwrap(),
                None,
            );
        }
    }

    fn update_readout(&self, change: impl FnOnce(&mut crate::call::Line) -> bool) {
        let mut g = self.inner.write().unwrap_or_else(|e| e.into_inner());
        if !change(&mut g.call) {
            return;
        }
        g.call.updates += 1;
        drop(g);
        self.broadcast_ws(&self.call_snapshot());
    }

    pub(crate) fn call_presence_changed(&self) {
        self.update_readout(|_| true)
    }

    pub(crate) fn record_call_delivery(&self, ids: &[String]) {
        self.update_readout(|line| {
            line.last_delivery = ids.to_vec();
            true
        })
    }
    pub(crate) fn call_activity(&self, doing: &[Value]) {
        let listed = self.list_actors(None);
        let mut activity = BTreeMap::new();
        for actor in listed["actors"].as_array().into_iter().flatten() {
            let Some(id) = actor["id"].as_str() else {
                continue;
            };
            let row = doing.iter().find(|row| {
                ["id", "session"].iter().any(|k| {
                    row[*k].is_string()
                        && (row[*k] == actor["thread_id"]
                            || row[*k] == actor["session_id"]
                            || row[*k] == id)
                })
            });
            if let Some(status) = row.and_then(|r| r["state"].as_str()) {
                activity.insert(id.to_string(), status.to_string());
            }
        }
        self.update_readout(|line| {
            if line.activity == activity {
                return false;
            }
            line.activity = activity;
            true
        });
    }
    pub(crate) fn speaking_on_call(&self, actor: &str, on: bool) {
        self.update_readout(|line| {
            if !line.visit.members.iter().any(|id| id == actor) {
                return false;
            }
            line.speakers.retain(|id| id != actor);
            if on {
                line.speakers.push(actor.into())
            }
            true
        });
    }

    pub(crate) fn pick_up(&self, actor: &Value, rules: &Value, revision: u64) {
        let Some(state) = self.surfaces_party().owner() else {
            return;
        };
        let Some(id) = actor["id"].as_str().map(String::from) else {
            return;
        };
        let name = actor["name"].as_str().unwrap_or("Your assistant");
        let work = actor["working_on"]
            .as_str()
            .filter(|s| !s.is_empty())
            .map(|s| s.chars().take(100).collect::<String>());
        let words = match work {
            Some(work) => format!("{name} here. I'm working on {work}."),
            None => format!("{name} here. What do you need?"),
        };
        if let Some(event) = rules["ring"].as_str().filter(|s| !s.is_empty()) {
            self.broadcast_ws(&json!({"type":"chime:event","event":event,"actor_id":id}));
        }
        self.update_readout(|line| {
            if line.revision != revision {
                return false;
            }
            line.pickup = Some("ringing".into());
            line.ringing = vec![id.clone()];
            true
        });
        let _ = std::thread::Builder::new()
            .name("xdive-call-pickup".into())
            .spawn(move || {
                if state.call_epoch().0 != revision
                    || state.call_snapshot()["ringing"] != json!([id])
                {
                    return;
                }
                let spoken = state.voice_runtime().speaks_replies()
                    && state
                        .voice_runtime()
                        .fast_reply()
                        .config
                        .play_audio_on_kokoro
                    && state.voice_volume(Some(&id)) > 0.0
                    && !state.is_actor_muted(Some(&id))
                    && crate::socket::dispatch_op(
                        &state,
                        "say",
                        json!({"text":words}).as_object().unwrap(),
                        Some(&id),
                        None,
                    )
                    .is_ok_and(|v| v["spoken"] == true);
                state.update_readout(|line| {
                    if line.revision != revision || !line.ringing.contains(&id) {
                        return false;
                    }
                    line.ringing.clear();
                    line.pickup = Some(if spoken { "answered" } else { "quiet" }.into());
                    true
                });
            });
    }
}

impl DaemonState {
    pub(crate) fn call_notice(&self, words: &str) {
        self.broadcast_ws(&json!({"type":"call:notice","words":words}));
        if let Some(state) = self
            .surfaces_party()
            .owner()
            .filter(|s| s.voice_runtime().speaks_replies())
        {
            let words = words.to_owned();
            let _ = std::thread::Builder::new()
                .name("xdive-call-notice".into())
                .spawn(move || {
                    let _ = state.voice_runtime().fast_reply().speak_kokoro(
                        &words,
                        None,
                        state.voice_volume(None),
                        false,
                    );
                });
        }
    }
    pub(crate) fn wait_for_message(&self, id: &str, revision: u64) -> Result<(), DaemonError> {
        let room = self.surfaces_party().active_room_id();
        let mut g = self.inner.write().unwrap_or_else(|e| e.into_inner());
        if g.call.revision != revision || g.call.message.is_some() {
            return Err(DaemonError::BadRequest("Choose again.".into()));
        }
        g.end_question();
        let before = g.targeted_actor_ids.clone();
        g.call.message = Some((id.into(), before, room));
        g.choose(&crate::call::explicit(vec![]));
        g.bump_call();
        drop(g);
        self.broadcast_ws(&self.call_snapshot());
        Ok(())
    }
    pub(crate) fn leave_call_message(&self, text: &str) -> Option<Value> {
        let mut g = self.inner.write().unwrap_or_else(|e| e.into_inner());
        let (id, before, room) = g.call.message.take()?;
        g.choose(&before);
        g.bump_call();
        drop(g);
        if self.surfaces_party().active_room_id() != room || self.is_actor_kicked(&id) {
            return Some(json!({"delivered":false}));
        }
        self.enqueue_heard_line(text, std::slice::from_ref(&id));
        self.broadcast_ws(&self.call_snapshot());
        Some(json!({"ok":true,"delivered":false,"queued":true,"targets":[id]}))
    }

    pub(crate) fn call_media(
        &self,
        action: &str,
        req: &Map<String, Value>,
        client: Option<&str>,
        view: &Value,
        rules: &Value,
    ) -> Result<Value, DaemonError> {
        let ai = crate::surfaces_party::is_an_ai(client);
        let denied =
            || DaemonError::Forbidden("Choose a shared excerpt for the current call.".into());
        if ai
            && (action != "clip"
                || !view["recipients"]
                    .as_array()
                    .is_some_and(|ids| ids.iter().any(|id| id == client.unwrap())))
        {
            return Err(denied());
        }
        if action == "stop" {
            self.broadcast_ws(&json!({"type":"call:stop"}));
            crate::voice::fast_reply::cancel_active_voice_turns();
            if let Some(state) = self.surfaces_party().owner() {
                let _ = std::thread::Builder::new()
                    .name("xdive-stop-call".into())
                    .spawn(move || state.voice_runtime().fast_reply().stop_kokoro_playback());
            }
            if view["automatic"] == true {
                return self.call_op(
                    json!({"action":"hangup","revision":view["revision"]})
                        .as_object()
                        .unwrap(),
                    None,
                );
            }
            let mut g = self.inner.write().unwrap_or_else(|e| e.into_inner());
            if g.call.revision == view["revision"].as_u64().unwrap() {
                g.end_question();
                g.call.ringing.clear();
                g.call.pickup = None;
                g.call.updates += 1;
            }
            drop(g);
            let status = self.call_snapshot();
            self.broadcast_ws(&status);
            return Ok(status);
        }
        let asset = req
            .get("asset")
            .and_then(Value::as_str)
            .ok_or_else(denied)?;
        let path = rules["assets"][asset]
            .as_str()
            .filter(|p| p.starts_with('/'))
            .ok_or_else(denied)?;
        if view["held"] == true || !view["members"].as_array().is_some_and(|m| !m.is_empty()) {
            return Err(denied());
        }
        if action == "asset" {
            return Ok(json!({"ok":true,"path":path}));
        }
        let max = rules["max_clip_seconds"].as_u64().unwrap_or(10).min(10) * 1000;
        let start = req.get("start_ms").and_then(Value::as_u64).unwrap_or(0);
        let duration = req
            .get("duration_ms")
            .and_then(Value::as_u64)
            .unwrap_or(max)
            .min(max);
        if duration == 0 || start > 86_400_000 {
            return Err(denied());
        }
        let event = json!({"ok":true,"type":"call:clip","asset":asset,"revision":view["revision"],"start_ms":start,"duration_ms":duration});
        self.broadcast_ws(&event);
        Ok(event)
    }
}

impl DaemonState {
    pub(crate) fn auto_pickup_enabled(&self) -> bool {
        fs::read(self.data_dir_resolved().join("call-auto.json"))
            .ok()
            .and_then(|data| serde_json::from_slice::<Value>(&data).ok())
            .is_some_and(|v| v["enabled"] == true)
    }
    pub(crate) fn set_auto_pickup(&self, enabled: bool) -> Result<Value, DaemonError> {
        let dir = self.data_dir_resolved();
        fs::create_dir_all(&dir).map_err(|e| DaemonError::Internal(e.to_string()))?;
        let mut g = self.inner.write().unwrap_or_else(|e| e.into_inner());
        let path = dir.join("call-auto.json");
        let tmp = dir.join("call-auto.new");
        fs::write(&tmp, json!({"enabled":enabled}).to_string())
            .and_then(|_| fs::rename(tmp, path))
            .map_err(|e| DaemonError::Internal(e.to_string()))?;
        let close = !enabled && g.call.visit.automatic;
        let revision = g.call.revision;
        g.call.updates += 1;
        drop(g);
        if close {
            return self.call_op(
                json!({"action":"hangup","revision":revision})
                    .as_object()
                    .unwrap(),
                None,
            );
        }
        let view = self.call_snapshot();
        self.broadcast_ws(&view);
        Ok(view)
    }

    /// The local recognizer can identify an address while the person's
    /// existing listening mode is running. A tool cannot submit observations.
    pub(crate) fn notice_address(&self, text: &str, turn: &str, rules: &Value) -> bool {
        let (revision, active, _) = self.call_epoch();
        if !active && !self.auto_pickup_enabled() {
            return false;
        }
        if active {
            let g = self.inner.read().unwrap_or_else(|e| e.into_inner());
            if g.call.message.is_some() || g.call.visit.held.is_some() {
                return false;
            }
        }
        let room = self.surfaces_party().active_room_id();
        let rows = self.listening_actors(Some(json!({"room_id":room}).as_object().unwrap()));
        let said = text.trim().to_lowercase();
        let matches: Vec<_> = rows
            .iter()
            .filter(|row| {
                let Some(name) = row["name"].as_str().filter(|s| !s.is_empty()) else {
                    return false;
                };
                rules["addresses"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                    .filter(|s| s.contains("{name}"))
                    .any(|form| {
                        let start = form.replace("{name}", &name.to_lowercase());
                        said.strip_prefix(&start).is_some_and(|rest| {
                            rest.is_empty() || rest.starts_with([' ', '.', '!', '?'])
                        })
                    })
            })
            .collect();
        if matches.is_empty() {
            return false;
        }
        if matches.len() != 1 {
            self.call_notice("Choose which chat you mean.");
            return true;
        }
        let row = matches[0];
        let action = if active {
            let g = self.inner.read().unwrap_or_else(|e| e.into_inner());
            if g.call.visit.members.iter().any(|id| row["id"] == *id) {
                if g.targeted_actor_ids.len() == 1 && row["id"] == g.targeted_actor_ids[0] {
                    return false;
                }
                "only"
            } else {
                "transfer"
            }
        } else {
            "addressed"
        };
        let request = json!({"action":action,"names":[row["name"]],"revision":revision});
        if let Ok(view) = self.call_op(request.as_object().unwrap(), None) {
            let Some(id) = row["id"].as_str() else {
                return true;
            };
            if view["recipients"] != json!([id]) {
                return true;
            }
            let said = crate::said::Said {
                text,
                modality: "voice",
                from: None,
                event_id: Some(turn),
                for_all: false,
                wakes: true,
                answered: false,
            };
            self.hand_over(&said, &[id.to_string()]);
        }
        true
    }
}

impl DaemonState {
    pub(crate) fn call_epoch(&self) -> (u64, bool, Option<Instant>) {
        let g = self.inner.read().unwrap_or_else(|e| e.into_inner());
        if g.call
            .question
            .as_ref()
            .is_some_and(|q| q.until <= Instant::now())
        {
            drop(g);
            self.expire_question();
            return self.call_epoch();
        }
        (
            g.call.revision,
            !g.call.visit.members.is_empty() || g.call.message.is_some(),
            g.call.changed,
        )
    }

    // A send must be non-blocking. The read guard makes the last check and
    // the enqueue one operation with respect to a switch or revocation.
    pub(crate) fn send_call_samples(&self, revision: u64, id: &str, enqueue: impl FnOnce()) {
        let g = self.inner.read().unwrap_or_else(|e| e.into_inner());
        if !g.call.question.as_ref().is_some_and(|q| !q.confirmed)
            && g.call.revision == revision
            && (g.targeted_actor_ids.is_empty()
                || g.targeted_actor_ids
                    .iter()
                    .any(|i| i == id && i != crate::hub_ops::NOBODY))
        {
            enqueue();
        }
    }

    pub(crate) fn call_targets(&self, proposed: &[String]) -> Option<Vec<String>> {
        let g = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let members = &g.call.visit.members;
        if members.is_empty() {
            return (g.call.revision > 0 && g.targeted_actor_ids == [crate::hub_ops::NOBODY])
                .then(Vec::new);
        }
        Some(
            g.targeted_actor_ids
                .iter()
                .filter(|i| members.contains(i) && (proposed.is_empty() || proposed.contains(i)))
                .cloned()
                .collect(),
        )
    }

    pub fn call_snapshot(&self) -> Value {
        let g = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let mut view = g.call.view(&g.targeted_actor_ids);
        drop(g);
        let room = self.surfaces_party().active_room_id();
        let listed = self.list_actors(Some(json!({"room_id":room}).as_object().unwrap()));
        if view["room"] == "" {
            view["room"] = json!(room);
        }
        view["auto_pickup"] = json!(self.auto_pickup_enabled());
        view["away_until"] = self.call_rules()["away_until"].clone();
        view["here"] = json!(listed["actors"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|r| r["present"] != 0 || r["held"] == true)
            .filter_map(|r| r["id"].as_str())
            .collect::<Vec<_>>());
        view
    }

    pub(crate) fn edit_call(
        &self,
        room: &str,
        action: &str,
        ids: Vec<String>,
        revision: Option<u64>,
        available: &[String],
        focus: Option<&str>,
        named: bool,
    ) -> Result<Value, DaemonError> {
        let mut g = self.inner.write().unwrap_or_else(|e| e.into_inner());
        if revision.is_some_and(|r| r != g.call.revision) {
            return Err(DaemonError::BadRequest(
                "The call changed. Choose again.".into(),
            ));
        }
        if focus.is_some_and(|f| action != "group" || !ids.iter().any(|i| i == f)) {
            return Err(DaemonError::BadRequest("Choose a group member.".into()));
        }
        if g.call.message.is_some() && action == "hangup" {
            let (_, before, _) = g.call.message.take().unwrap();
            g.choose(&before);
            g.bump_call();
            drop(g);
            let view = self.call_snapshot();
            self.broadcast_ws(&view);
            return Ok(view);
        }
        let targets = g
            .call
            .message
            .as_ref()
            .map(|m| &m.1)
            .or_else(|| g.call.question.as_ref().map(|q| &q.before))
            .unwrap_or(&g.targeted_actor_ids)
            .clone();
        let automatic = action == "addressed";
        if automatic
            && (!g.call.visit.members.is_empty() || !self.auto_pickup_enabled() || ids.len() != 1)
        {
            return Err(DaemonError::Forbidden(
                "Automatic pickup is off or a call is active.".into(),
            ));
        }
        let action = if automatic { "call" } else { action };
        let old = g.call.visit.members.clone();
        let mut to = g
            .call
            .edit(room, action, ids.clone(), &targets, available)?;
        g.call.left = old
            .into_iter()
            .filter(|id| !g.call.visit.members.contains(id))
            .collect();
        if named {
            g.call.named = ids;
            g.call.named_at = Some(Instant::now());
            g.call.updates += 1;
        }
        if matches!(action, "call" | "group" | "transfer") {
            g.call.visit.automatic = automatic;
        }
        if action == "undo" {
            g.call.visit.automatic = false
        }
        g.call.ringing.clear();
        if g.call.message.take().is_some() || g.call.question.take().is_some() || focus.is_some() {
            g.bump_call();
        }
        if let Some(id) = focus {
            to = vec![id.to_string()];
        }
        g.choose(&to);
        let members = g.call.visit.members.clone();
        g.call.speakers.retain(|id| members.contains(id));
        if g.call.visit.members.is_empty() {
            g.call.deadline = None;
            g.call.speakers.clear();
            g.call.pickup = None;
        } else if matches!(
            action,
            "call" | "group" | "transfer" | "add" | "resume" | "undo"
        ) {
            let seconds = self.call_rules()["visit_seconds"]
                .as_u64()
                .unwrap_or(180)
                .min(86400);
            g.call.deadline =
                (seconds > 0).then(|| Instant::now() + std::time::Duration::from_secs(seconds));
        }
        drop(g);
        let view = self.call_snapshot();
        self.broadcast_ws(&view);
        Ok(view)
    }
}

impl InnerState {
    pub(super) fn lose_endpoint(&mut self, id: &str) {
        if self.call.consent.as_ref().is_some_and(|c| {
            c.actor == id
                || c.request["ids"]
                    .as_array()
                    .is_some_and(|ids| ids.iter().any(|i| i == id))
        }) {
            self.call.consent = None;
        }
        if self.call.visit.members.iter().any(|i| i == id) {
            self.end_question();
        }
        let v = &mut self.call.visit;
        let lost = |who: &String| who == id;
        if !v.members.iter().any(lost) && !v.prior.iter().any(lost) {
            self.call.undo = None;
            return;
        }
        v.members.retain(|i| !lost(i));
        if let Some(held) = v.held.as_mut() {
            held.retain(|i| !lost(i));
        }
        if v.prior.iter().any(lost) {
            v.prior.retain(|i| !lost(i));
            v.prior = crate::call::explicit(std::mem::take(&mut v.prior));
        }
        self.call.left = vec![id.into()];
        self.call.speakers.retain(|i| i != id);
        self.call.ringing.retain(|i| i != id);
        if v.members.is_empty() {
            *v = Default::default();
            self.call.pickup = None;
            self.call.deadline = None;
        }
        let to = self
            .targeted_actor_ids
            .iter()
            .filter(|i| !lost(i))
            .cloned()
            .collect();
        self.choose(&crate::call::explicit(to));
        self.call.undo = None;
        self.call.revision += 1;
        self.call.changed = Some(Instant::now());
    }

    pub(super) fn choose(&mut self, allowed: &[String]) {
        if self.targeted_actor_ids != allowed {
            let before = std::mem::replace(&mut self.targeted_actor_ids, allowed.to_vec());
            self.chosen_before
                .retain(|(until, _)| until.elapsed() < std::time::Duration::from_secs(600));
            self.chosen_before.push((Instant::now(), before));
        }
    }
}
