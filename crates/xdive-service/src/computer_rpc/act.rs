//! `act`: does what an AI's lines say, one after the other. Each line is read (`line.rs`), aimed at a thing as it is now
//! (`things.rs`), judged, and only then handed to the app. The first that does not work ends the call, because each step
//! builds on the one before.

use super::desks::LONGEST_QUESTION;
use super::line::{self, Key, Line, On};
use super::things::{Asking, NoThing, MAY_TAKE};
use super::{
    client, held_by_the_person, make_rpc_envelope, shown_as, signs, text, who, yes, ComputerRpcHub, FailedStep, HOW_THE_PERSON_ENDS_IT, MAY_NOT_LOOK, NEXT_CMD_SEQ,
    ONLY_THE_PERSON_ALLOWS_DRIVE,
};
use crate::element_store::{AxElementRecord, AxSnapshotTable};
use crate::look_up::{is_nameless, is_written_in, quoted, said, takes_a_press, things_at, For};
use crate::state::{now_unix_ms, ServiceError, ServiceState};
use crate::target_resolver::{load_target_resolver_policy, AttemptReceipt, TargetResolverPolicy};
use serde_json::{json, Map, Value};
use std::sync::atomic::Ordering;
use std::sync::{mpsc, Arc, OnceLock};
use std::time::{Duration, Instant};

/// How long the first step after a rest waits for a picture of how the screen is before it.
const WAITS_FOR_THE_SCREEN: Duration = Duration::from_secs(1);
/// How long one line may take.
const MS_FOR_A_LINE: u64 = 5_000;
const ONLY_PLANNED: &str = "only planned: xDive is in Preview, so nothing was clicked or typed";
const LOOK_FIRST: &str = "Twice in a row this did not work. Look at the screen with xdive_observe or xdive_elements before you try again.";

/// How one line went. `said`: what the AI reads behind its line.
struct Did {
    said: String,
    ok: bool,
    /// Why it did not work although it was tried. A question or a refusal is no failure.
    failed: Option<String>,
}

impl Did {
    fn ok(said: String) -> Self {
        Self { said, ok: true, failed: None }
    }

    fn not(said: String) -> Self {
        Self { said, ok: false, failed: None }
    }
}

/// A line made ready: what the app gets, and what it touches there.
struct Aim {
    wire: String,
    /// The app's own list and number of the thing. The app does it only while the thing is still what that list says.
    handle: Option<(String, u32)>,
    /// A named control whose window receives a coordinate action, such as a scroll.
    window_element: Option<(String, u32)>,
    /// The read that named the target, also when it was found by position.
    read: Option<String>,
    /// `el_press` and the like for a thing, empty for a place.
    action: &'static str,
    on: Vec<AxElementRecord>,
    /// Nothing else there looks like one of these.
    is_alone: bool,
    /// What its Return or Space does.
    key: Option<ByKey>,
    /// The title of the window that has the keyboard.
    window: Option<String>,
    /// It presses something, and nobody can tell what.
    is_unknown: bool,
    /// Several windows have something at that place, and the list doesn't say which is in front.
    lies_over_another: bool,
    place: Option<(i32, i32)>,
}

impl Aim {
    /// Surely what an earlier look found: it differs in its number at most, and neither time anything looked like it.
    fn is_still(&self, before: &Aim) -> bool {
        let but_the_number = |el: &AxElementRecord| AxElementRecord { n: 0, ..el.clone() };
        self.is_alone && before.is_alone && self.on.iter().map(but_the_number).eq(before.on.iter().map(but_the_number))
    }
}

/// A key does what a click does: it presses the thing that has the keyboard, or the button its window keeps for Return. Or it
/// sends what stands in a field.
enum ByKey {
    Presses(AxElementRecord),
    Sends(AxElementRecord),
}

impl ByKey {
    /// `field`: the one the line itself names. None: the key only writes, or nobody can tell.
    fn of(line: &Line, field: Option<&AxElementRecord>, list: &AxSnapshotTable, policy: &TargetResolverPolicy) -> Option<Self> {
        let on = field.or(list.has_keyboard.as_ref());
        let pressed = on.filter(|el| takes_a_press(el, policy)).cloned().map(Self::Presses);
        let sends = |with_cmd| on.filter(|el| is_written_in(el, policy) && crate::owner_rules::return_sends(&el.all_names(), with_cmd)).cloned().map(Self::Sends);
        match line.return_or_space()? {
            Key::Space => pressed,
            Key::Return { with_cmd: true } => sends(true),
            // In a text of many lines Return begins the next one, whatever button the window has.
            Key::Return { .. } if on.is_some_and(|el| el.role == "AXTextArea") => sends(false),
            Key::Return { .. } => list.return_presses.clone().map(Self::Presses).or(pressed).or_else(|| sends(false)),
        }
    }
}

/// A Return or Space the app held back: it would press a button, and that is judged first.
struct HeldKey {
    id: String,
    /// The button that has the keys, or for a Return in a field those of its form. One without a name when nobody can tell.
    presses: Vec<AxElementRecord>,
    in_a_field: bool,
    window: Option<String>,
}

/// What the person said yes to. It counts for nothing else that is asked in the same words.
#[derive(Clone, PartialEq)]
struct Yes {
    question: String,
    apps: Vec<String>,
    tier: String,
    /// Role, name, dialog, what it is in and its app, for each thing.
    to: Vec<[String; 5]>,
    window: Option<String>,
    /// Of something nobody can name.
    place: Option<(i32, i32)>,
}

impl HeldKey {
    fn read(id: &str, said: &Value) -> Self {
        let text = |key: &str| said[key].as_str().filter(|text| !text.is_empty()).map(String::from);
        let names = said["presses"].as_str().unwrap_or("").split('\u{1f}');
        let one = |name: &str| AxElementRecord {
            role: text("role").unwrap_or_else(|| "AXButton".to_string()),
            title: Some(name.to_string()).filter(|name| !name.is_empty()),
            dialog: text("dialog"),
            enabled: true,
            ..AxElementRecord::default()
        };
        Self { id: id.to_string(), presses: names.map(one).collect(), in_a_field: said["in_a_field"] == "true", window: text("window") }
    }
}

pub(super) struct Call<'a> {
    turn: &'a crate::state::ActionTurn,
    hub: &'a ComputerRpcHub,
    state: &'a ServiceState,
    req: &'a Map<String, Value>,
    who: String,
    session: String,
    tx: mpsc::Sender<String>,
    mode: String,
    confirmations: bool,
    apps: Vec<String>,
    held: Vec<String>,
    frame_seq: Option<u32>,
    /// What the AI is told when somebody stopped this.
    stopped: Arc<OnceLock<&'static str>>,
    policy: TargetResolverPolicy,
    held_back: Option<HeldKey>,
    /// Only for the line it was given for.
    allowed: Option<Yes>,
    // For an answer with all its details.
    attempts: Vec<AttemptReceipt>,
    fallbacks: Vec<Value>,
    via: String,
    executed: Option<String>,
    landed: bool,
    seen: Value,
}

impl ComputerRpcHub {
    /// `act`: `{lines, expected_text?, expected_role?, detailed?, marks_by?}`. The answer has one line for each line.
    pub fn op_act(&self, state: &ServiceState, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        self.act_on_turn(state, req, &state.action_turn(None, None))
    }

    pub(crate) fn act_on_turn(&self, state: &ServiceState, req: &Map<String, Value>, turn: &crate::state::ActionTurn) -> Result<Value, ServiceError> {
        let event = req.get("event");
        let (lines, mut read) = if let Some(event) = event {
            if req.contains_key("lines") || req.contains_key("line") { return Err(ServiceError::BadRequest("Choose one event.".into())); }
            let step = super::native::act(event)?;
            (vec![step.verb.clone()], vec![Ok(step)])
        } else {
            let lines = lines(req);
            let read = lines.iter().map(|line| line::read(line)).collect::<Vec<_>>();
            (lines, read)
        };
        if lines.is_empty() {
            return Err(ServiceError::BadRequest("Give at least one line in lines, like click \"Send\".".to_string()));
        }
        // Where marks have a tool of their own, a line does not draw: it could only say pixels.
        if let Some(tool) = text(req, "marks_by") {
            for line in read.iter_mut().filter(|line| line.as_ref().is_ok_and(Line::is_a_mark)) {
                *line = Err(format!("to mark something, call {tool} with the words you see on it, like at: \"Send\""));
            }
        }
        let is_harmless = read.iter().all(|line| line.as_ref().is_ok_and(Line::is_harmless));
        if !is_harmless {
            self.may_look(None)?;
        }
        let who = who(req);
        if yes(req, "reset_escalation") {
            self.reset_actor_escalation(&who);
        }
        if let Some(stuck) = self.paused(&who).filter(|_| !is_harmless) {
            return Ok(stuck);
        }
        let mut call = self.begin(state, req, is_harmless, turn)?;
        if event.is_some() {
            call.frame_seq = Some(self.lock().take_observation(req, &call.session, read[0].as_ref().unwrap())?);
        }
        let mut results: Vec<String> = Vec::with_capacity(lines.len());
        let mut all_ok = true;
        for (at, (line, read)) in lines.iter().zip(read).enumerate() {
            let is_last = at + 1 == lines.len();
            let did = match read {
                Ok(read) => call.line(&read, is_last)?,
                Err(why) => Did::not(format!("error: {why}")),
            };
            results.push(format!("{line} ({})", did.said));
            if did.ok {
                continue;
            }
            all_ok = false;
            call.landed = false;
            if let Some(reason) = did.failed {
                let expected = |key| text(req, key).filter(|_| is_last).map(String::from);
                let step = FailedStep::new(line, expected("expected_text"), expected("expected_role"), &call.seen, reason);
                // xDive's own workers wait until somebody has looked. Any other AI is told to look itself.
                let has_a_boss = text(req, "actor_id").or(text(req, "actor")).is_some();
                match self.strike(&who, step, req.get("step_started_at_ms").and_then(Value::as_i64), has_a_boss, &results) {
                    Some(stuck) if has_a_boss => return Ok(stuck),
                    Some(_) => results.push(LOOK_FIRST.to_string()),
                    None => {}
                }
            }
            if !is_harmless {
                match lines.len() - at - 1 {
                    0 => {}
                    1 => results.push("The line after it was not done, because each step builds on the one before.".to_string()),
                    left => results.push(format!("The {left} lines after it were not done, because each step builds on the one before.")),
                }
                break;
            }
        }
        if all_ok && !is_harmless {
            self.reset_actor_escalation(&who);
        }
        if !yes(req, "detailed") && text(req, "expected_text").is_none() {
            return Ok(json!(results));
        }
        let (strikes, limit) = self.strikes(&who);
        Ok(json!({
            "ok": all_ok,
            "landed": all_ok && call.landed,
            "via": call.via,
            "executed_rung_id": call.executed,
            "used_fallback_to_screen": call.attempts.iter().any(|tried| !tried.structured && tried.ok),
            "fallback_reasons": call.fallbacks,
            "verified": call.seen["verified"],
            "matched_text": call.seen["matched_text"],
            "verify_ms": call.seen["verify_ms"],
            "evidence": { "matched_text": call.seen["matched_text"], "verify_ms": call.seen["verify_ms"] },
            "attempts": call.attempts,
            "escalated": false,
            "paused": false,
            "actor_id": who,
            "strikes": strikes,
            "strike_limit": limit,
            "results": results,
        }))
    }

    fn begin<'a>(&'a self, state: &'a ServiceState, req: &'a Map<String, Value>, is_harmless: bool, turn: &'a crate::state::ActionTurn) -> Result<Call<'a>, ServiceError> {
        self.remember_before(); // what `check` compares with
        self.live.look(); // whoever does something looks at what it does
        let frame_seq = self.picture_number();
        let stopped = Arc::new(OnceLock::new());
        let picked = self.lock().picked_mode.clone();
        if !is_harmless && held_by_the_person(&picked).is_some() {
            self.tell_the_mode_held(&picked);
        }
        let mut g = self.lock();
        g.running.retain(|(_, step)| step.strong_count() > 0);
        g.running.push((client(req).to_string(), Arc::downgrade(&stopped)));
        let session = g.active_session.as_ref().ok_or_else(|| ServiceError::BadRequest(MAY_NOT_LOOK.to_string()))?;
        if g.mode == "drive" && !g.drive_consent && !is_harmless {
            return Err(ServiceError::Forbidden(ONLY_THE_PERSON_ALLOWS_DRIVE.to_string()));
        }
        // Only Drive can send unnamed keys to the app in front.
        let apps = g.target_app.iter().chain(g.frontmost_app.iter().filter(|_| g.mode == "drive"));
        Ok(Call {
            turn,
            hub: self,
            state,
            req,
            who: who(req),
            session: session.session_id.clone(),
            tx: session.outbound_tx.clone(),
            mode: g.mode.clone(),
            confirmations: g.confirmations,
            apps: apps.cloned().collect(),
            held: g.held_keys.clone(),
            frame_seq,
            stopped,
            policy: load_target_resolver_policy(),
            held_back: None,
            allowed: None,
            attempts: Vec::new(),
            fallbacks: Vec::new(),
            via: "os_ax".to_string(),
            executed: None,
            landed: true,
            seen: Value::Null,
        })
    }
}

#[cfg(test)]
thread_local! {
    pub(super) static BEFORE_ENQUEUE: std::cell::Cell<Option<Box<dyn FnOnce()>>> = const { std::cell::Cell::new(None) };
}

impl Call<'_> {
    pub(super) fn check_session(&self, session: Option<&str>) -> Result<(), ServiceError> {
        if let Some(why) = self.stopped.get() { return Err(ServiceError::Forbidden(why.to_string())); }
        if session != Some(self.session.as_str()) { return Err(ServiceError::Forbidden(MAY_NOT_LOOK.into())); }
        Ok(())
    }

    pub(super) fn enqueue(&self, send: impl FnOnce() -> bool) -> Result<bool, ServiceError> {
        #[cfg(test)]
        if let Some(before) = BEFORE_ENQUEUE.take() { before(); }
        self.state.with_action(self.turn, send)
    }

    fn tell(&self, what: &str, data: Value) -> bool {
        self.tx.send(make_rpc_envelope(what, Some(&self.session), data)).is_ok()
    }

    fn line(&mut self, line: &Line, is_last: bool) -> Result<Did, ServiceError> {
        if line.verb == "say" {
            let g = self.hub.lock();
            self.check_session(g.active_session.as_ref().map(|app| app.session_id.as_str()))?;
            self.enqueue(|| self.tell("say", json!({ "text": line.text })))?;
            return Ok(Did::ok("ok".to_string()));
        }
        let (mut tries, mut looks) = (self.policy.stale_target_retry_limit + 1, 0);
        (self.held_back, self.allowed) = (None, None);
        let mut before: Option<Aim> = None;
        loop {
            let aim = match self.aim(line) {
                Ok(aim) => aim,
                Err(NoThing { said, tried }) => {
                    self.attempts.extend(tried);
                    return Ok(Did::not(format!("error: {said}")));
                }
            };
            if before.take().is_some_and(|before| !aim.is_still(&before)) {
                self.allowed = None; // the yes was for the one before, and this may be the next one in its place
            }
            if let (Some((x, y)), "type", None) = (aim.place, line.verb.as_str(), &aim.handle) {
                // Only the picture shows the field: click it, then type.
                let click = Line { verb: "click".to_string(), on: vec![On::Place(x.into(), y.into())], ..Line::default() };
                let clicked = self.line(&click, false)?;
                return if clicked.ok { self.line(&Line { on: Vec::new(), ..line.clone() }, is_last) } else { Ok(clicked) };
            }
            if line.verb == "focus" && aim.handle.is_none() {
                return self.line(&Line { verb: "click".to_string(), ..line.clone() }, is_last); // the app can only click there
            }
            if let Some(why) = self.stopped.get() {
                return Ok(Did::not(why.to_string()));
            }
            let id = format!("c_{:012}", NEXT_CMD_SEQ.fetch_add(1, Ordering::Relaxed));
            if !line.is_harmless() {
                if let Some(refused) = self.judge(line, &aim, &id)? {
                    return Ok(refused);
                }
            }
            match self.hand_over(line, &aim, &id, is_last)? {
                // It changed between the look and the press. Look again, once.
                Did { failed: Some(why), .. } if why == "stale_target" && !self.req.contains_key("event") && tries > 1 && !line.on.is_empty() => {
                    tries -= 1;
                    self.fallbacks.push(json!({ "rung_id": self.via, "reason": "stale_target_retry" }));
                    before = Some(aim);
                }
                // Judged now, and sent again. Something else may have got the keys while the person thought about it: that is
                // judged too, and then it is enough.
                Did { failed: Some(why), .. } if why == NEEDS_A_LOOK && looks < 2 => {
                    if looks > 0 {
                        self.allowed = None; // it is another one than the app was told
                    }
                    looks += 1;
                }
                did => return Ok(did),
            }
        }
    }

    /// Finds what the line touches, as it is on the screen now.
    fn aim(&mut self, line: &Line) -> Result<Aim, NoThing> {
        let mut places: Vec<(i32, i32)> = Vec::new();
        let mut on: Vec<AxElementRecord> = Vec::new();
        let mut read = None;
        let (mut handle, mut is_alone) = (None, true);
        for (at, what) in line.on.iter().enumerate() {
            if let On::Place(x, y) = what {
                places.push((x.round() as i32, y.round() as i32));
                continue;
            }
            let want = match line.verb.as_str() {
                "scroll" => For::Place { areas_first: true },
                "drag" if at > 0 => For::Place { areas_first: false },
                _ => For::Action,
            };
            let found = self.hub.meant(Asking { state: self.state, who: &self.who, policy: &self.policy }, what, want, None)?;
            read = found.table_id.clone();
            if at == 0 {
                handle = found.handle();
            }
            is_alone &= found.is_alone;
            self.attempts.extend(found.attempts);
            self.via = found.via;
            places.push((found.x, found.y));
            on.extend(found.thing);
        }
        let holds_the_mouse = line.verb == "hold" && line.keys.first().is_some_and(|key| key == "mouse");
        let presses = holds_the_mouse || line.keys.is_empty() && line.is(&["click", "double", "right_click", "press"]);
        let mut lies_over_another = false;
        if on.is_empty() && (presses || line.verb == "drag") {
            // What lies there is asked of the app right before it is pressed. The mouse button goes down where the pointer is.
            let (list, is_now) = self.hub.things(None, MAY_TAKE);
            if let Some(list) = list.filter(|_| is_now) {
                let at = if holds_the_mouse { list.pointer } else { places.last().copied() }; // a drag counts by where it ends
                if at.iter().chain(&places).any(|at| list.is_closed(*at)) {
                    return Err(line::error("password_manager").to_string().into()); // and nobody is asked about what lies under it
                }
                // Any of them can be the one in front, so the riskiest is judged.
                let check = line.for_the_check(&line.for_places(&places));
                let here = at.map(|(x, y)| things_at((x.into(), y.into()), &list, &self.policy)).unwrap_or_default();
                if let Some((el, is_risky)) = self.riskiest(&here, |_| check.clone()) {
                    lies_over_another = !is_risky && at.is_some_and(|at| list.lies_over_another(at));
                    read = Some(list.table_id.clone());
                    on.push(el.clone());
                }
            }
        }
        if line.verb == "scroll" && places.is_empty() {
            let (w, h) = self.hub.latest_frame_dims();
            let (list, _) = self.hub.things(None, MAY_TAKE);
            places.push(list.and_then(|list| list.middle()).unwrap_or((w as i32 / 2, h as i32 / 2)));
        }
        let list_now = || { let (list, is_now) = self.hub.things(None, MAY_TAKE); list.filter(|_| is_now) };
        let (key, window) = match &self.held_back {
            // The app knows at the very moment what the key would press.
            Some(held) => {
                let presses: Vec<_> = held.presses.iter().filter(|el| !(held.in_a_field && crate::owner_rules::only_sends(el.display_name()))).collect();
                let field = || on.first().cloned().or_else(|| list_now()?.has_keyboard).unwrap_or_default();
                let sends = presses.len() < held.presses.len();
                let key = match self.riskiest(&presses, |el| pressing(line, "", el)) {
                    Some((el, is_risky)) if is_risky || !sends => ByKey::Presses(el.clone()),
                    _ => ByKey::Sends(field()),
                };
                (Some(key), held.window.clone())
            }
            None => match line.return_or_space().and_then(|_| list_now()) {
                Some(list) => (ByKey::of(line, on.first(), &list, &self.policy), list.keys_window),
                None => (None, None),
            },
        };
        let is_unknown = match &key {
            Some(ByKey::Presses(el)) => is_nameless(el, &self.policy),
            _ => presses && (lies_over_another || on.first().is_none_or(|el| is_nameless(el, &self.policy))),
        };
        let place = places.first().copied();
        let window_element = if line.takes_a_thing() { None } else { handle.take() };
        let (wire, action) = match &handle {
            Some((_, n)) => line.for_thing(*n),
            None => (line.for_places(&places), ""),
        };
        Ok(Aim { wire, handle, window_element, read, action, on, is_alone, key, window, is_unknown, lies_over_another, place })
    }

    /// What xDive's own check says about something that is done to these things.
    fn check(&self, does: Value, to: &[Value]) -> Result<Value, ServiceError> {
        self.state.evaluate_action_gate(&json!({
            "cmd": does,
            "targets": to,
            "platform": "macos",
            "mode": "mutating",
            "confirmations": self.confirmations,
            "held": self.held,
            "app": self.apps.first(),
            "use_local_fallback": true,
        }))
    }

    /// The first of some things that would ask, else the first of them, and whether it would. `does`: what is done to one.
    fn riskiest<'e>(&self, of: &[&'e AxElementRecord], does: impl Fn(&Value) -> Value) -> Option<(&'e AxElementRecord, bool)> {
        let asks = |el: &&&AxElementRecord| {
            let known = el.to_safe_json(&self.policy.redact_secure_roles);
            is_nameless(el, &self.policy) || !self.check(does(&known), &[known]).is_ok_and(|said| said["verdict"]["action"] == "allow")
        };
        let risky = of.iter().find(asks);
        risky.or(of.first()).map(|el| (*el, risky.is_some()))
    }

    /// Whether it may be done: xDive's own check first, then the person's rules, which nothing loosens. None: go ahead.
    fn judge(&mut self, line: &Line, aim: &Aim, id: &str) -> Result<Option<Did>, ServiceError> {
        // Preview only. A table reference names the same snapshot the app will recheck before acting.
        let by = shown_as(self.state, &self.who);
        let mut started = json!({ "cmd_id": id, "frame_seq": self.frame_seq, "by": by });
        if let Some((table, n)) = &aim.handle {
            started["element"] = json!({ "table": table, "n": n });
        } else if let Some((x, y)) = aim.place {
            started["target"] = json!({ "x": x, "y": y, "display": 0 });
        }
        self.tell("computer.safety.started", started);

        let pressed = match &aim.key {
            Some(ByKey::Presses(el)) => Some(el),
            _ => None,
        };
        let known: Vec<Value> = aim.on.iter().chain(pressed).map(|el| el.to_safe_json(&self.policy.redact_secure_roles)).collect();
        let mut check = line.for_the_check(&aim.wire);
        if let Some(known) = known.last().filter(|_| pressed.is_some() && (line.verb == "press" || self.held_back.is_some())) {
            check = pressing(line, &aim.wire, known);
        } else if let Some(known) = known.first().filter(|_| aim.handle.is_some()) {
            check = pressing(line, &aim.wire, known);
            check["verb"] = json!(aim.action);
        }
        let judged = self.check(check, &known)?;
        let mut action = judged["verdict"]["action"].as_str().unwrap_or("confirm").to_string();
        let mut reason = judged["verdict"]["reason"].as_str().unwrap_or("").to_string();
        let risk = &judged["verdict"]["risk"];
        // What quits or closes something asks whatever else is said, and so does everything while nobody can check it.
        let closing = judged["closes_reason"].as_str().is_some_and(|why| !why.is_empty());
        let always_asks = judged["nobody_checked"] == true || closing;

        // The things of an app say which app that is. A line without one works in the apps xDive works in.
        let apps: Vec<String> = match aim.on.first().or(pressed).and_then(|el| el.app.clone()) {
            Some(app) if self.mode != "drive" => vec![app],
            Some(app) => std::iter::once(app).chain(self.apps.iter().skip(1).cloned()).collect(),
            None => self.apps.iter().cloned().chain(line.text.clone().filter(|_| line.verb == "open")).collect(),
        };
        let mut described = json!({
            "tool": "xdive_act",
            "action_kind": line.verb,
            "pattern": aim.wire,
            "title": aim.wire,
            "target": apps.first().cloned().unwrap_or_default(),
            "modality": text(self.req, "modality").unwrap_or("mcp"),
            "now_ms": now_unix_ms() as u64,
        });
        for key in ["taint", "taint_sources", "speaker_verified", "speaker_similarity"] {
            if let Some(value) = self.req.get(key) {
                described[key] = value.clone();
            }
        }
        let auto = self.state.evaluate_auto_approve(&described)?;
        let why = auto["reason"].as_str().unwrap_or("");
        // Also when it is risky anyway: with xDive's own questions off, that alone would let it through.
        let is_tainted = why.starts_with("taint_firewall:");
        if is_tainted && action == "allow" {
            (action, reason) = ("confirm".to_string(), why.to_string());
        } else if action == "confirm" && !always_asks && auto["auto_execute"] == true {
            (action, reason) = ("allow".to_string(), why.to_string());
        }

        // Without a name of its own it is called that, not by the name of the row around it.
        let name = aim.on.last().or(pressed).filter(|_| !aim.is_unknown).map_or("", |el| el.display_name());
        let (does, called) = match &aim.key {
            Some(ByKey::Presses(el)) => ("press", el.display_name()),
            Some(ByKey::Sends(_)) => ("press", "send"),
            None => (line.verb.as_str(), name),
        };
        let rule = crate::owner_rules::check(self.state, &signs(self.state, self.req), &apps, does, called);
        // What nobody can name, nobody can judge: it asks, unless a rule lets this AI or this app be.
        if aim.is_unknown && action == "allow" && rule.as_ref().is_none_or(|(decision, _)| decision != "auto") {
            (action, reason) = ("confirm".to_string(), "xdive can't tell what is there".to_string());
        }
        // A web address opens nothing on a desktop: the app says how to do it there.
        let beside = line.text.as_deref().filter(|name| line.verb == "open" && !name.contains("://")).and_then(|name| self.hub.one_app_beside(name));
        let beside = beside.filter(|_| action != "deny" && rule.as_ref().is_none_or(|(decision, _)| decision != "auto"));
        if let Some(only) = &beside {
            (action, reason) = ("confirm".to_string(), format!("one app: {}", if only.is_empty() { "one app" } else { only }));
        }
        if action == "confirm" && !self.confirmations && !is_tainted && !always_asks && beside.is_none() {
            action = "allow".to_string();
        }
        // The owner's own rules come last: nothing above can loosen them.
        if let Some((decision, rule)) = rule.filter(|(decision, _)| action != "deny" && decision != "auto") {
            action = if decision == "off" { "deny" } else { "confirm" }.to_string();
            reason = format!("your rule: {rule}");
        }
        // Generic DATA-driven window policy (`~/.xdive/window-policy.json`) also enforces `act: block | ask`.
        if action != "deny" {
            let win_doc = crate::window_policy::load(&crate::window_policy::policy_path_for(self.state));
            let actor_tag = signs(self.state, self.req);
            for app_name in &apps {
                let target = crate::window_policy::WindowTarget {
                    app: Some(app_name.as_str()),
                    ..Default::default()
                };
                let d_owner = crate::window_policy::evaluate(&win_doc, &target, "owner_ai");
                let d_named = if actor_tag.is_empty() { None } else { Some(crate::window_policy::evaluate(&win_doc, &target, &actor_tag)) };
                let chosen = match d_named {
                    Some(ref dn) if dn.rule_id.is_some() && dn.act != "allow" => dn,
                    _ => &d_owner,
                };
                if chosen.act == "block" {
                    action = "deny".to_string();
                    reason = format!("window policy rule: {}", chosen.rule_label.as_deref().unwrap_or(app_name));
                    break;
                } else if chosen.act == "ask" && action == "allow" {
                    action = "confirm".to_string();
                    reason = format!("window policy rule: {}", chosen.rule_label.as_deref().unwrap_or(app_name));
                }
            }
        }

        let finished = |outcome: &str, reason: &str| json!({ "cmd_id": id, "by": by, "outcome": outcome, "risk": risk, "reason": reason, "withdrawn": outcome == "block" && [DECLINED, NOBODY_ANSWERED].contains(&reason) });
        if action == "deny" {
            self.tell("computer.safety.finished", finished("block", &reason));
            return Ok(Some(Did::not(format!("blocked: {reason}"))));
        }
        if action == "confirm" {
            // What is typed goes into the field, whatever its Return presses then.
            let on = match line.verb.as_str() {
                "type" => aim.on.last().map(|el| el.display_name()),
                _ => (aim.is_unknown || !aim.on.is_empty() || pressed.is_some()).then_some(name),
            };
            let short = question(line, aim, on, apps.first(), &reason);
            // Only the person's copy gets the window contents. The same question, including those details,
            // goes into Yes, so a retry with a changed recipient or total asks again.
            let mut question = short.clone();
            if !aim.is_unknown && aim.key.is_none() && line.is(&["click", "press", "double"]) {
                if let (Some(read), [target]) = (&aim.read, aim.on.as_slice()) {
                    let screen = self.hub.lock();
                    if let Some(table) = screen.element_store.lookup_table(read) {
                        for detail in window_details(target, table, &self.policy.redact_secure_roles) {
                            question.push('\n');
                            question.push_str(&detail);
                        }
                    }
                }
            }
            let tier = judged["confirmation_tier"].as_str().unwrap_or("standard");
            let one = |el: &AxElementRecord, of: [Option<&String>; 2]| [el.role.clone(), el.display_name().to_string(), el.dialog.clone().unwrap_or_default(), of[0].cloned().unwrap_or_default(), of[1].cloned().unwrap_or_default()];
            let yes = Yes {
                question: question.clone(),
                apps: if closing { apps.clone() } else { Vec::new() },
                tier: if closing { tier.into() } else { String::new() },
                // What a held key presses is named by the app alone, so it has no more than that.
                to: aim.on.iter().map(|el| one(el, [el.inside.as_ref(), el.app.as_ref()])).chain(pressed.map(|el| one(el, [None, None]))).collect(),
                window: aim.window.clone(),
                place: aim.place.filter(|_| aim.is_unknown),
            };
            let answer = if self.allowed.as_ref() == Some(&yes) {
                Some(true)
            } else if closing {
                // One prompt for concurrent retries. A duplicate never inherits the original answer.
                let key = (client(self.req).to_owned(), aim.wire.clone(), apps.clone());
                {
                    let mut g = self.hub.lock();
                    let app = g.active_session.as_mut().filter(|a| a.session_id == self.session)
                        .ok_or_else(|| ServiceError::Forbidden(MAY_NOT_LOOK.into()))?;
                    if app.closing.contains_key(&key) {
                        drop(g);
                        self.tell("computer.safety.finished", finished("block", "already pending"));
                        return Ok(Some(Did::not("not done: this request is already waiting for the person".into())));
                    }
                    app.closing.insert(key.clone(), id.into());
                }
                let answer = self.ask(id, &question, tier);
                if let Some(app) = self.hub.lock().active_session.as_mut().filter(|a| a.session_id == self.session) {
                    if app.closing.get(&key).is_some_and(|held| held == id) { app.closing.remove(&key); }
                }
                answer
            } else { self.ask(id, &question, tier) };
            if answer != Some(true) {
                self.tell("computer.safety.finished", finished("block", if answer.is_some() { DECLINED } else { NOBODY_ANSWERED }));
                let why = self.stopped.get().map_or_else(|| not_allowed(&short, answer), |why| why.to_string());
                return Ok(Some(Did::not(why)));
            }
            self.allowed = Some(yes);
        }
        self.tell("computer.safety.finished", finished("allow", &reason));
        Ok(None)
    }

    /// Asks the person and waits for the answer. None: there was none.
    fn ask(&self, id: &str, question: &str, tier: &str) -> Option<bool> {
        let may_take = self.req.get("confirm_timeout_ms").and_then(Value::as_u64).map_or(LONGEST_QUESTION, |ms| Duration::from_millis(ms.clamp(250, 120_000)));
        let me = self.state.whoami(client(self.req));
        self.hub.ask_the_person((client(self.req), me["name"].as_str().or(me["kind"].as_str())), id, question, tier, may_take, None)
    }

    /// Gives it to the app and waits until it is done.
    fn hand_over(&mut self, line: &Line, aim: &Aim, id: &str, is_last: bool) -> Result<Did, ServiceError> {
        let expected = text(self.req, "expected_text").filter(|_| is_last);
        let number = |key: &str| self.req.get(key).and_then(Value::as_u64);
        let verify_ms = number("verify_timeout_ms").unwrap_or(self.hub.escalation_policy().verify_timeout_ms).min(15_000);
        let mut command = json!({ "cmd_id": id, "line": aim.wire, "mode": self.mode, "by": shown_as(self.state, &self.who) });
        if let Some(event) = self.req.get("event") {
            command["native"] = event.clone();
        }
        if let Some((list, n)) = &aim.handle {
            command["element"] = json!({ "table": list, "n": n });
            command["action"] = json!(aim.action);
        }
        if let Some((list, n)) = &aim.window_element {
            command["window_element"] = json!({ "table": list, "n": n });
        }
        if let Some(held) = &self.held_back {
            command["judged"] = json!(held.id);
        }
        if self.frame_seq.is_none() && !line.is_harmless() {
            self.frame_seq = self.hub.picture_before_a_step(WAITS_FOR_THE_SCREEN);
        }
        if let Some(seq) = self.frame_seq {
            command["seq"] = json!(seq);
            command["frame_seq"] = json!(seq);
        }
        if let Some(expected) = expected {
            command["expected_text"] = json!(expected);
            command["expected_role"] = json!(text(self.req, "expected_role"));
            command["verify_timeout_ms"] = json!(verify_ms);
        }
        self.hub.lock().last_act_ts_ms = Some(now_unix_ms());
        let start = Instant::now();
        let waits = if line.verb == "wait" { line.more.parse().unwrap_or(0) } else { 0 };
        let ms = number("timeout_ms").unwrap_or(MS_FOR_A_LINE).clamp(50, 30_000) + waits + if expected.is_some() { verify_ms } else { 0 };
        let answer = self.hub.ask_app_on_turn(client(self.req), "computer.commands", id, json!({ "cmds": [command] }), Duration::from_millis(ms), Some(self))?;

        let of = |key: &str| if answer[key].is_null() { answer["observed"][key].clone() } else { answer[key].clone() };
        if expected.is_some() {
            self.seen = json!({ "verified": of("verified") == true, "matched_text": of("matched_text"), "verify_ms": of("verify_ms") });
        }
        self.landed = answer["landed"] != false;
        let is_sent = !matches!(self.mode.as_str(), "dry-run" | "guide");
        let on = match aim.lies_over_another {
            true if is_sent => pressed_there(&answer["observed"], &self.policy),
            _ => went_to(line, aim.on.first(), &answer["observed"], is_sent, &self.policy),
        };
        if let Some(why) = self.stopped.get().filter(|_| answer["ok"] != true) {
            return Ok(Did::not(why.to_string()));
        }
        if answer["error"] == NEEDS_A_LOOK {
            self.held_back = Some(HeldKey::read(id, &answer["observed"]));
        }
        // The app says what became of the thing: it is gone, it moved, it is called something else. Without that only the list is old.
        if answer["error"] == "stale_target" && !answer["observed"]["detail"].is_null() {
            self.allowed = None;
        }
        let route = answer["observed"]["via"].as_str().or_else(|| answer["via"].as_str());
        let did = match (answer["ok"] == true, expected) {
            (true, _) if self.mode == "dry-run" && !line.touches_nothing() => {
                self.landed = false;
                let is_picked = held_by_the_person(&self.hub.lock().picked_mode).is_some();
                Did::not(if is_picked { format!("{ONLY_PLANNED}. {HOW_THE_PERSON_ENDS_IT}") } else { ONLY_PLANNED.to_string() })
            }
            (false, _) => {
                let why = answer["error"].as_str().unwrap_or("it did not work");
                Did { said: format!("error: {}", line::error(why)), ok: false, failed: Some(why.to_string()) }
            }
            (true, Some(expected)) if of("verified") != true => {
                Did { said: format!("unverified: {expected}"), ok: false, failed: Some(format!("expected_text not verified: {expected}")) }
            }
            (true, Some(_)) => Did::ok(format!("ok{on}; verified")),
            (true, None) if route == Some("ax-select") => Did::ok(format!("selected{on}")),
            (true, None) if matches!(route, Some("pid-events" | "hid-events")) && line.is(&["click", "double", "right_click", "type"]) => {
                self.seen = json!({"verified":false});
                Did::ok(format!("input sent{on}. Result unverified"))
            }
            (true, None) => Did::ok(format!("ok{on}")),
        };
        if is_sent && did.ok && self.landed {
            self.executed = route.map(String::from);
        }
        self.attempts.push(AttemptReceipt {
            tier_or_rung: route.unwrap_or("unknown").to_string(),
            structured: !matches!(route, Some("hid-events" | "pid-events")) || aim.place.is_none(),
            ok: did.ok && self.landed,
            duration_ms: start.elapsed().as_secs_f64() * 1000.0,
            cost_usd: 0.0,
            reason: did.failed.clone(),
        });
        Ok(did)
    }
}

/// What the app says when it held a key back.
const NEEDS_A_LOOK: &str = "needs_a_look";

/// A thing is pressed, as the check on risky actions reads it.
fn pressing(line: &Line, wire: &str, known: &Value) -> Value {
    let mut check = line.for_the_check(wire);
    check["verb"] = json!("el_press");
    check["element"] = known.clone();
    check["has_element"] = json!(true);
    check
}

const DECLINED: &str = "declined by user";
const NOBODY_ANSWERED: &str = "nobody answered";

/// What an AI hears when it may not: what the person was asked, and whether they said no or were not there.
fn not_allowed(question: &str, answer: Option<bool>) -> String {
    match answer {
        Some(_) => format!("declined: the person was asked '{question}?' and said no"),
        None => format!("not done: the person was asked '{question}?' and did not answer. Tell them what you need, and try again when they are there"),
    }
}

/// What a click by its place pressed where several windows lie, as the app saw it. Only what it pressed itself has a name: after
/// a click with the mouse it says what has the keyboard, and that can be anything.
fn pressed_there(observed: &Value, policy: &TargetResolverPolicy) -> String {
    let own = |key: &str| observed[key].as_str().map(String::from);
    match own("role").filter(|_| matches!(observed["via"].as_str(), Some("ax-press" | "ax-focus"))) {
        Some(role) => format!(", {}", said(&AxElementRecord { role, title: own("title"), label: own("label"), ..AxElementRecord::default() }, policy)),
        None => ", but what it pressed there isn't known. Look whether it did what you meant, or name the thing".to_string(),
    }
}

/// Where it went, as the app saw it: `, into "To", a field in the window "Dear Anna" of Mail`. So an AI notices when its words
/// went somewhere else, and is never told a plain ok about keys nobody can say where they went.
fn went_to(line: &Line, on: Option<&AxElementRecord>, observed: &Value, is_sent: bool, policy: &TargetResolverPolicy) -> String {
    let own = |key: &str| observed[key].as_str().map(str::trim).filter(|words| !words.is_empty());
    if let Some(why) = own("but") {
        return format!(", but {}", line::error(why));
    }
    let (app, window, named) = (own("app"), own("window"), on.map(|el| format!(", {}", said(el, policy))));
    let place = app.map(|app| window.map_or_else(|| app.to_string(), |window| format!("the window {} of {app}", quoted(window))));
    if let Some(named) = named {
        let told = place.filter(|_| window.is_some()).map_or_else(|| named.clone(), |place| format!("{named}, in {place}"));
        let is_away = is_sent && own("away") == Some("true");
        return if is_away { format!("{told}. It isn't on the desktop in view, so look with xdive_elements whether it worked") } else { told };
    }
    if !is_sent || !matches!(line.verb.as_str(), "type" | "press") {
        return String::new();
    }
    let field = own("role").filter(|_| line.verb == "type").map(|role| {
        let own = |key: &str| own(key).map(String::from);
        AxElementRecord { role: role.to_string(), title: own("title"), label: own("label"), ..AxElementRecord::default() }
    });
    let is_no_field = field.as_ref().is_some_and(|field| !is_written_in(field, policy));
    let into = field.filter(|_| !is_no_field).map(|field| format!("into {} ", said(&field, policy))).unwrap_or_default();
    let place = place.map_or_else(String::new, |place| format!(", {into}in {place}"));
    let doubts = match (app, window, is_no_field) {
        (None, ..) => "where it went isn't known. Look whether it arrived",
        (_, None, true) => "which window isn't known, and no field there has the cursor. Look whether it arrived, or name the field",
        (_, None, false) => "which window isn't known. Look whether it arrived",
        (.., true) => "no field there has the cursor. Look whether it arrived, or name the field",
        _ => return place,
    };
    format!("{place}, but {doubts}")
}

/// Show only explicitly labelled values in the very same window or sheet. A second match is ambiguous.
/// Never copy the rest of the window, a hidden value, or another line into the question.
fn window_details(target: &AxElementRecord, table: &AxSnapshotTable, secure: &[String]) -> Vec<String> {
    let Some(group) = target.window_group.as_ref() else { return vec![] };
    if table.truncated || target.role != "AXButton" { return vec![] }
    let name = target.display_name();
    let labels: &[(&str, &[&str])] = if crate::owner_rules::matches_kind(name, "payments") {
        &[("Total", &["total", "order total", "amount due"]), ("Shop", &["shop", "merchant", "store"])]
    } else if crate::owner_rules::only_sends(name) {
        &[("To", &["to", "recipient", "recipients"]), ("First line", &["body", "message", "message body"])]
    } else if name.eq_ignore_ascii_case("delete") || name.eq_ignore_ascii_case("move to trash") {
        &[("Item", &["item", "file name", "item name", "file"])]
    } else {
        return vec![]
    };
    let mut details = Vec::new();
    for (caption, fields) in labels {
        let mut matching = table.elements.iter().filter(|el| {
            el.window_group.as_ref() == Some(group) && el.app == target.app && el.dialog == target.dialog
                && matches!(el.role.as_str(), "AXStaticText" | "AXTextArea" | "AXTextField" | "AXComboBox")
                && !el.is_secure(secure)
                && el.title.as_ref().or(el.label.as_ref()).is_some_and(|label|
                    fields.iter().any(|field| label.trim().trim_end_matches(':').eq_ignore_ascii_case(field)))
        });
        let Some(value) = matching.next().and_then(|el| el.value.as_deref()) else { continue };
        if matching.next().is_some() { continue }
        let first = value.lines().next().unwrap_or("").trim();
        if first.is_empty() || (*caption != "First line" && value.lines().count() > 1) { continue }
        let mut chars = first.chars().filter(|c| !c.is_control() && !matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'));
        let mut shown: String = chars.by_ref().take(100).collect();
        if chars.next().is_some() { shown.push('…') }
        details.push(format!("{caption}: {shown}"));
    }
    details
}

#[test]
fn details_belong_to_one_window_and_only_to_the_question() {
    let element = |title: &str, value: &str| AxElementRecord {
        role: "AXTextField".into(), title: Some(title.into()), value: Some(value.into()), window_group: Some("one".into()), ..Default::default()
    };
    let button = |name: &str| AxElementRecord { role: "AXButton".into(), ..element(name, "") };
    let mut table = AxSnapshotTable {
        elements: vec![element("To:", "a@example.com"), element("Body", "Hi!\nPrivate"), element("Total", "$15"), element("Shop", "Books"),
            element("File name", "Notes.txt"), AxElementRecord { window_group: Some("two".into()), ..element("To", "b@example.com") }],
        ..Default::default()
    };
    assert_eq!(window_details(&button("Send"), &table, &[]), ["To: a@example.com", "First line: Hi!"]);
    assert_eq!(window_details(&button("Buy"), &table, &[]), ["Total: $15", "Shop: Books"]);
    assert_eq!(window_details(&button("Delete"), &table, &[]), ["Item: Notes.txt"]);
    assert!(window_details(&button("Next"), &table, &[]).is_empty());
    table.elements.push(element("To", "somebody else"));
    table.elements[1].role = "AXSecureTextField".into();
    assert!(window_details(&button("Send"), &table, &[]).is_empty());
}

/// What the person is asked, in their words: `Press "Delete account" in Bank`, `Type "hello" into "Notes"`. `on`: the name of
/// what it touches. Why it asks is told only where that is something the person knows: a rule of theirs, or that an app closes.
fn question(line: &Line, aim: &Aim, on: Option<&str>, app: Option<&String>, why: &str) -> String {
    let short = |words: &str| {
        let words = words.split_whitespace().collect::<Vec<_>>().join(" ");
        let cut = words.chars().take(39).collect::<String>();
        if words.chars().count() <= 40 { words } else { format!("{}…", cut.trim_end()) }
    };
    let called = |name: &str| if name.trim().is_empty() { "something without a name".to_string() } else { format!("\"{}\"", short(name)) };
    let does = match (line.verb.as_str(), on.map(called), &line.text) {
        ("type", Some(field), Some(text)) => format!("Type \"{}\" into {field}", short(text)),
        ("type", None, Some(text)) => format!("Type \"{}\"", short(text)),
        ("open", _, Some(name)) => format!("Open \"{}\"", short(name)),
        ("hold", Some(thing), _) if line.keys.first().is_some_and(|key| key == "mouse") => format!("Hold the mouse button down on {thing}"),
        ("double", Some(thing), _) => format!("Double-click {thing}"),
        ("right_click", Some(thing), _) => format!("Right-click {thing}"),
        ("drag", Some(thing), _) => format!("Drag something to {thing}"),
        (_, Some(thing), _) => format!("Press {thing}"),
        _ => {
            let line = short(&aim.wire);
            line.chars().take(1).flat_map(char::to_uppercase).chain(line.chars().skip(1)).collect()
        }
    };
    let is_blank = line.verb == "type" && line.text.as_deref().is_some_and(|text| text.trim().is_empty());
    let does = match &aim.key {
        Some(ByKey::Presses(el)) if is_blank => format!("Press {}", called(el.display_name())),
        Some(ByKey::Sends(field)) if line.verb == "press" => format!("Send what stands in {}", called(field.display_name())),
        Some(ByKey::Sends(_)) => format!("{does} and send it"),
        Some(ByKey::Presses(el)) if line.verb == "type" => format!("{does}, then press {}", called(el.display_name())),
        _ => does,
    };
    let place = app.filter(|_| line.verb != "open").map(|app| format!(" in {}", short(app))).unwrap_or_default();
    let why = match why.split_once(": ") {
        Some(("your rule", _)) => format!(" ({why})"),
        Some(("quits or closes", _)) => " (quits or closes)".to_string(),
        Some(("one app", only)) => format!(" on its own desktop (you show AIs only {only})"),
        _ => String::new(),
    };
    format!("{does}{place}{why}")
}

/// `lines` as a list, or as one text with a line for each.
fn lines(req: &Map<String, Value>) -> Vec<String> {
    let given: Vec<&str> = match req.get("lines").or(req.get("line")) {
        Some(Value::Array(lines)) => lines.iter().filter_map(Value::as_str).collect(),
        Some(Value::String(lines)) => vec![lines],
        _ => Vec::new(),
    };
    let mut out: Vec<String> = Vec::new();
    for text in given {
        // A line break in quotes is part of what is typed. Any other ends the line.
        let (mut line, mut is_quoted, mut before) = (String::new(), false, ' ');
        for c in text.chars() {
            is_quoted ^= c == '"' && before != '\\';
            before = c;
            if c == '\n' && !is_quoted {
                out.push(std::mem::take(&mut line));
            } else {
                line.push(c);
            }
        }
        out.push(line);
    }
    out.iter().map(|line| line.trim().to_string()).filter(|line| !line.is_empty()).collect()
}
