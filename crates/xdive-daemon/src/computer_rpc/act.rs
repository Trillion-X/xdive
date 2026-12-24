//! `act`: does what an AI's lines say, one after the other. Each line is read (`line.rs`), aimed at a thing as it is now
//! (`things.rs`), judged, and only then handed to the app. The first that does not work ends the call, because each step
//! builds on the one before.

use super::line::{self, Line, On};
use super::things::{Asking, NoThing, MAY_TAKE};
use super::{make_rpc_envelope, shown_as, signs, text, who, yes, ComputerRpcHub, FailedStep, NEXT_CMD_SEQ, NEXT_CONFIRM_SEQ, NOT_OPEN, ONLY_THE_PERSON_ALLOWS_DRIVE};
use crate::action_ladder::{load_ladder_config, resolve_ladder};
use crate::element_store::AxElementRecord;
use crate::look_up::{is_nameless, said, thing_at};
use crate::state::{now_epoch_ms, DaemonError, DaemonState};
use crate::target_resolver::{load_target_resolver_policy, AttemptReceipt, TargetResolverPolicy};
use serde_json::{json, Map, Value};
use std::sync::atomic::Ordering;
use std::sync::mpsc;
use std::time::{Duration, Instant};

/// How long one line may take, and how long the person has for a question.
const MS_FOR_A_LINE: u64 = 5_000;
const MS_FOR_THE_PERSON: u64 = 60_000;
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
    /// `el_press` and the like for a thing, empty for a place.
    action: &'static str,
    on: Vec<AxElementRecord>,
    /// It presses something, and nobody can tell what.
    is_unknown: bool,
    place: Option<(i32, i32)>,
}

struct Call<'a> {
    hub: &'a ComputerRpcHub,
    state: &'a DaemonState,
    req: &'a Map<String, Value>,
    who: String,
    session: String,
    tx: mpsc::Sender<String>,
    mode: String,
    confirmations: bool,
    apps: Vec<String>,
    held: Vec<String>,
    frame_seq: Option<u32>,
    /// How often everything was stopped before this began.
    stops: u64,
    policy: TargetResolverPolicy,
    /// What the last question was that the person said yes to.
    allowed: Option<String>,
    // For an answer with all its details.
    attempts: Vec<AttemptReceipt>,
    fallbacks: Vec<Value>,
    via: String,
    landed: bool,
    seen: Value,
}

impl ComputerRpcHub {
    /// `act`: `{lines, expected_text?, expected_role?, detailed?, marks_by?}`. The answer has one line for each line.
    pub fn op_act(&self, state: &DaemonState, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let lines = lines(req);
        if lines.is_empty() {
            return Err(DaemonError::BadRequest("Give at least one line in lines, like click \"Send\".".to_string()));
        }
        let mut read: Vec<Result<Line, String>> = lines.iter().map(|line| line::read(line)).collect();
        // Where marks have a tool of their own, a line does not draw: it could only say pixels.
        if let Some(tool) = text(req, "marks_by") {
            for line in read.iter_mut().filter(|line| line.as_ref().is_ok_and(Line::is_a_mark)) {
                *line = Err(format!("to mark something, call {tool} with the words you see on it, like at: \"Send\""));
            }
        }
        let is_harmless = read.iter().all(|line| line.as_ref().is_ok_and(Line::is_harmless));
        let who = who(req);
        if yes(req, "reset_escalation") {
            self.reset_actor_escalation(&who);
        }
        if let Some(stuck) = self.paused(&who).filter(|_| !is_harmless) {
            return Ok(stuck);
        }
        let mut call = self.begin(state, req, is_harmless)?;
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
        let ladder = resolve_ladder(&load_ladder_config(), &lines.join("; "), call.apps.first().map(String::as_str), text(req, "domain"), None, &[]);
        let (strikes, limit) = self.strikes(&who);
        Ok(json!({
            "ok": all_ok,
            "landed": all_ok && call.landed,
            "via": call.via,
            "executed_rung_id": ladder.selected_rung_id,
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

    fn begin<'a>(&'a self, state: &'a DaemonState, req: &'a Map<String, Value>, is_harmless: bool) -> Result<Call<'a>, DaemonError> {
        if !is_harmless {
            self.want_screen(); // for whoever looks at what came of it; this does not wait
        }
        let mut g = self.lock();
        g.pre_act_frame_jpeg = g.picture_now().map(|frame| frame.jpeg_bytes.clone()); // what `check` compares with
        let session = g.active_session.as_ref().ok_or_else(|| DaemonError::BadRequest(NOT_OPEN.to_string()))?;
        if g.mode == "drive" && !g.drive_consent && !is_harmless {
            return Err(DaemonError::Forbidden(ONLY_THE_PERSON_ALLOWS_DRIVE.to_string()));
        }
        // It works in the app it is set to, else in the one in front. Drive types into the one in front all the same.
        let apps = g.target_app.iter().chain(&g.frontmost_app).take(if g.mode == "drive" { 2 } else { 1 });
        Ok(Call {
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
            frame_seq: g.picture_now().map(|frame| frame.seq),
            stops: g.cancelled_epoch,
            policy: load_target_resolver_policy(),
            allowed: None,
            attempts: Vec::new(),
            fallbacks: Vec::new(),
            via: "os_ax".to_string(),
            landed: true,
            seen: Value::Null,
        })
    }
}

impl Call<'_> {
    fn tell(&self, what: &str, data: Value) -> bool {
        self.tx.send(make_rpc_envelope(what, Some(&self.session), data)).is_ok()
    }

    fn line(&mut self, line: &Line, is_last: bool) -> Result<Did, DaemonError> {
        if line.verb == "say" {
            self.tell("say", json!({ "text": line.text }));
            return Ok(Did::ok("ok".to_string()));
        }
        let mut tries = self.policy.stale_target_retry_limit + 1;
        loop {
            tries -= 1;
            let aim = match self.aim(line) {
                Ok(aim) => aim,
                Err(NoThing { said, tried }) => {
                    self.attempts.extend(tried);
                    return Ok(Did::not(format!("error: {said}")));
                }
            };
            if let (Some((x, y)), "type", None) = (aim.place, line.verb.as_str(), &aim.handle) {
                // Only the picture shows the field: click it, then type.
                let click = Line { verb: "click".to_string(), on: vec![On::Place(x.into(), y.into())], ..Line::default() };
                let clicked = self.line(&click, false)?;
                return if clicked.ok { self.line(&Line { on: Vec::new(), ..line.clone() }, is_last) } else { Ok(clicked) };
            }
            if self.hub.lock().cancelled_epoch != self.stops {
                return Ok(Did::not(STOPPED.to_string()));
            }
            let id = format!("c_{:012}", NEXT_CMD_SEQ.fetch_add(1, Ordering::Relaxed));
            if !line.is_harmless() {
                if let Some(refused) = self.judge(line, &aim, &id)? {
                    return Ok(refused);
                }
            }
            match self.hand_over(line, &aim, &id, is_last) {
                // It changed between the look and the press. Look again, once.
                Did { failed: Some(why), .. } if why == "stale_target" && tries > 0 && !line.on.is_empty() => {
                    self.fallbacks.push(json!({ "rung_id": self.via, "reason": "stale_target_retry" }));
                }
                did => return Ok(did),
            }
        }
    }

    /// Finds what the line touches, as it is on the screen now.
    fn aim(&mut self, line: &Line) -> Result<Aim, NoThing> {
        let mut places: Vec<(i32, i32)> = Vec::new();
        let mut on: Vec<AxElementRecord> = Vec::new();
        let mut handle = None;
        for what in &line.on {
            if let On::Place(x, y) = what {
                places.push((x.round() as i32, y.round() as i32));
                continue;
            }
            let found = self.hub.meant(Asking { state: self.state, who: &self.who, policy: &self.policy }, what, None)?;
            handle = found.handle();
            self.attempts.extend(found.attempts);
            self.via = found.via;
            places.push((found.x, found.y));
            on.extend(found.thing);
        }
        let holds_the_mouse = line.verb == "hold" && line.keys.first().is_some_and(|key| key == "mouse");
        let presses = holds_the_mouse || line.keys.is_empty() && line.is(&["click", "double", "right_click", "press"]);
        if on.is_empty() && (presses || line.verb == "drag") {
            // What lies there is asked of the app right before it is pressed. The mouse button goes down where the pointer is.
            let (list, is_now) = self.hub.things(None, MAY_TAKE);
            if let Some(list) = list.filter(|_| is_now) {
                let at = if holds_the_mouse { list.pointer } else { places.last().copied() }; // a drag counts by where it ends
                on.extend(at.and_then(|(x, y)| thing_at((x.into(), y.into()), &list, &self.policy)).cloned());
            }
        }
        if line.verb == "scroll" && places.is_empty() {
            let (w, h) = self.hub.latest_frame_dims();
            let (list, _) = self.hub.things(None, MAY_TAKE);
            places.push(list.and_then(|list| list.middle()).unwrap_or((w as i32 / 2, h as i32 / 2)));
        }
        let is_unknown = presses && on.first().is_none_or(|el| is_nameless(el, &self.policy));
        let place = places.first().copied();
        let handle = handle.filter(|_| line.takes_a_thing());
        let (wire, action) = match &handle {
            Some((_, n)) => line.for_thing(*n),
            None => (line.for_places(&places), ""),
        };
        Ok(Aim { wire, handle, action, on, is_unknown, place })
    }

    /// Whether it may be done: xDive's own check first, then the person's rules, which nothing loosens. None: go ahead.
    fn judge(&mut self, line: &Line, aim: &Aim, id: &str) -> Result<Option<Did>, DaemonError> {
        let place = aim.place.filter(|_| aim.handle.is_none());
        let mut started = json!({ "cmd_id": id, "frame_seq": self.frame_seq });
        if let Some((x, y)) = place {
            started["target"] = json!({ "x": x, "y": y, "display": 0 });
        }
        self.tell("computer.safety.started", started);

        let known: Vec<Value> = aim.on.iter().map(|el| el.to_safe_json(&self.policy.redact_secure_roles)).collect();
        let mut check = line.for_the_check(&aim.wire);
        if let Some(known) = known.first().filter(|_| aim.handle.is_some()) {
            check["verb"] = json!(aim.action);
            check["element"] = known.clone();
            check["has_element"] = json!(true);
        }
        let judged = self.state.evaluate_action_gate(&json!({
            "cmd": check,
            "targets": known,
            "platform": "macos",
            "mode": "mutating",
            "confirmations": self.confirmations,
            "held": self.held,
            "app": self.apps.first(),
            "use_local_fallback": true,
        }))?;
        let mut action = judged["verdict"]["action"].as_str().unwrap_or("confirm").to_string();
        let mut reason = judged["verdict"]["reason"].as_str().unwrap_or("").to_string();
        let risk = &judged["verdict"]["risk"];
        let closes = judged["closes_reason"].as_str().is_some_and(|why| !why.is_empty());

        // The things of an app say which app that is. A line without one works in the apps xDive works in.
        let apps: Vec<String> = match aim.on.first().and_then(|el| el.app.clone()) {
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
            "now_ms": now_epoch_ms() as u64,
        });
        for key in ["taint", "taint_sources", "speaker_verified", "speaker_similarity"] {
            if let Some(value) = self.req.get(key) {
                described[key] = value.clone();
            }
        }
        let mut is_tainted = false;
        if let Ok(auto) = self.state.evaluate_auto_approve(&described) {
            let why = auto["reason"].as_str().unwrap_or("");
            if why.starts_with("taint_firewall:") && action == "allow" {
                (action, reason, is_tainted) = ("confirm".to_string(), why.to_string(), true);
            } else if action == "confirm" && !closes && auto["auto_execute"] == true {
                (action, reason) = ("allow".to_string(), why.to_string());
            }
        }

        // Without a name of its own it is called that, not by the name of the row around it.
        let name = aim.on.last().filter(|_| !aim.is_unknown).map_or("", |el| el.display_name());
        let rule = crate::owner_rules::check(self.state, &signs(self.state, self.req), &apps, &line.verb, name);
        // What nobody can name, nobody can judge: it asks, unless a rule lets this AI or this app be.
        if aim.is_unknown && action == "allow" && rule.as_ref().is_none_or(|(decision, _)| decision != "auto") {
            (action, reason) = ("confirm".to_string(), "xdive can't tell what is there".to_string());
        }
        if action == "confirm" && !self.confirmations && !is_tainted && !closes {
            action = "allow".to_string();
        }
        // The owner's own rules come last: nothing above can loosen them.
        if let Some((decision, rule)) = rule.filter(|(decision, _)| action != "deny" && decision != "auto") {
            action = if decision == "off" { "deny" } else { "confirm" }.to_string();
            reason = format!("your rule: {rule}");
        }

        let finished = |outcome: &str, reason: &str| json!({ "cmd_id": id, "outcome": outcome, "risk": risk, "reason": reason, "withdrawn": outcome == "block" && reason == DECLINED });
        if action == "deny" {
            self.tell("computer.safety.finished", finished("block", &reason));
            return Ok(Some(Did::not(format!("blocked: {reason}"))));
        }
        if action == "confirm" {
            let touches = aim.is_unknown || !aim.on.is_empty();
            let question = question(line, &aim.wire, touches.then_some(name), apps.first(), &reason);
            let tier = judged["confirmation_tier"].as_str().unwrap_or("standard");
            if self.allowed.as_ref() != Some(&question) && !self.ask(id, &question, tier) {
                self.tell("computer.safety.finished", finished("block", DECLINED));
                return Ok(Some(Did::not("declined".to_string())));
            }
            self.allowed = Some(question);
        }
        self.tell("computer.safety.finished", finished("allow", &reason));
        Ok(None)
    }

    /// Asks the person and waits for the answer.
    fn ask(&self, id: &str, question: &str, tier: &str) -> bool {
        let ms = self.req.get("confirm_timeout_ms").and_then(Value::as_u64).unwrap_or(MS_FOR_THE_PERSON).clamp(250, 120_000);
        let asked = format!("cfm_{:012}", NEXT_CONFIRM_SEQ.fetch_add(1, Ordering::Relaxed));
        let (tell, told) = mpsc::channel::<bool>();
        self.hub.lock().pending_confirm_waiters.insert(asked.clone(), tell);
        self.tell("computer.label.updated", json!({ "label": "Waiting for you" }));
        self.tell("confirm.request", json!({ "confirm_id": asked, "cmd_id": id, "summary": question, "countdown_s": ms as f64 / 1000.0, "confirmation_tier": tier }));
        let yes = told.recv_timeout(Duration::from_millis(ms)).unwrap_or(false);
        self.hub.lock().pending_confirm_waiters.remove(&asked);
        self.tell("computer.label.updated", json!({ "label": "Working" }));
        yes
    }

    /// Gives it to the app and waits until it is done.
    fn hand_over(&mut self, line: &Line, aim: &Aim, id: &str, is_last: bool) -> Did {
        let expected = text(self.req, "expected_text").filter(|_| is_last);
        let number = |key: &str| self.req.get(key).and_then(Value::as_u64);
        let verify_ms = number("verify_timeout_ms").unwrap_or(self.hub.escalation_policy().verify_timeout_ms).min(15_000);
        let mut command = json!({ "cmd_id": id, "line": aim.wire, "mode": self.mode, "by": shown_as(self.state, &self.who) });
        if let Some((list, n)) = &aim.handle {
            command["element"] = json!({ "table": list, "n": n });
            command["action"] = json!(aim.action);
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
        self.hub.lock().last_act_ts_ms = Some(now_epoch_ms());
        let start = Instant::now();
        let waits = if line.verb == "wait" { line.more.parse().unwrap_or(0) } else { 0 };
        let ms = number("timeout_ms").unwrap_or(MS_FOR_A_LINE).clamp(50, 30_000) + waits + if expected.is_some() { verify_ms } else { 0 };
        let answer = self.hub.ask_app("computer.commands", id, json!({ "cmds": [command] }), Duration::from_millis(ms));

        let of = |key: &str| if answer[key].is_null() { answer["observed"][key].clone() } else { answer[key].clone() };
        if expected.is_some() {
            self.seen = json!({ "verified": of("verified") == true, "matched_text": of("matched_text"), "verify_ms": of("verify_ms") });
        }
        self.landed = answer["landed"] != false;
        let on = aim.on.first().map(|el| format!(", {}", said(el, &self.policy))).unwrap_or_default();
        let did = match (answer["ok"] == true, expected) {
            (false, _) if answer["error"] == "cancelled" => Did::not(STOPPED.to_string()),
            (false, _) => {
                let why = answer["error"].as_str().unwrap_or("it did not work");
                Did { said: format!("error: {}", line::error(why)), ok: false, failed: Some(why.to_string()) }
            }
            (true, Some(expected)) if of("verified") != true => {
                Did { said: format!("unverified: {expected}"), ok: false, failed: Some(format!("expected_text not verified: {expected}")) }
            }
            (true, Some(_)) => Did::ok(format!("ok{on}; verified")),
            (true, None) => Did::ok(format!("ok{on}")),
        };
        self.attempts.push(AttemptReceipt {
            tier_or_rung: if aim.handle.is_some() { "os_ax" } else { "screen_pixel" }.to_string(),
            structured: aim.handle.is_some(),
            ok: did.ok && self.landed,
            duration_ms: start.elapsed().as_secs_f64() * 1000.0,
            cost_usd: 0.0,
            reason: did.failed.clone(),
        });
        did
    }
}

const DECLINED: &str = "declined by user";
const STOPPED: &str = "stopped by the person";

/// What the person is asked, in their words: `Press "Delete account" in Bank`, `Type "hello" into "Notes"`. `on`: the name of
/// what it touches. Why it asks is told only where that is something the person knows: a rule of theirs, or that an app closes.
fn question(line: &Line, wire: &str, on: Option<&str>, app: Option<&String>, why: &str) -> String {
    let short = |words: &str| {
        let words = words.split_whitespace().collect::<Vec<_>>().join(" ");
        let cut = words.chars().take(39).collect::<String>();
        if words.chars().count() <= 40 { words } else { format!("{}…", cut.trim_end()) }
    };
    let on = on.map(|name| if name.trim().is_empty() { "something without a name".to_string() } else { format!("\"{}\"", short(name)) });
    let does = match (line.verb.as_str(), on, &line.text) {
        ("type", Some(field), Some(text)) => format!("Type \"{}\" into {field}", short(text)),
        ("type", None, Some(text)) => format!("Type \"{}\"", short(text)),
        ("open", _, Some(name)) => format!("Open \"{}\"", short(name)),
        ("hold", Some(thing), _) => format!("Hold the mouse button down on {thing}"),
        ("double", Some(thing), _) => format!("Double-click {thing}"),
        ("right_click", Some(thing), _) => format!("Right-click {thing}"),
        ("drag", Some(thing), _) => format!("Drag something to {thing}"),
        (_, Some(thing), _) => format!("Press {thing}"),
        _ => {
            let line = short(wire);
            line.chars().take(1).flat_map(char::to_uppercase).chain(line.chars().skip(1)).collect()
        }
    };
    let place = app.filter(|_| line.verb != "open").map(|app| format!(" in {}", short(app))).unwrap_or_default();
    let why = match why.split_once(": ") {
        Some(("your rule", _)) => format!(" ({why})"),
        Some(("quits or closes", _)) => " (quits or closes)".to_string(),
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
