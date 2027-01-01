//! A participant sees a permitted frame and spends it on one native event.
//! The existing action gate judges the same event the Mac will receive.
use super::{client, line::{self, Line, On}, ComputerRpcInner, Map, ServiceError, Value};

pub(super) struct Observation {
    session: String,
    target: Option<String>,
    mode: String,
    seq: u32,
    size: (u32, u32),
}

impl ComputerRpcInner {
    pub(super) fn observe(&mut self, req: &Map<String, Value>, seq: u32, w: u32, h: u32) {
        let Some(app) = self.active_session.as_ref().filter(|a| a.owner) else { return };
        let id = client(req);
        if id.is_empty() { return }
        if self.seen_by.len() >= 128 { self.seen_by.clear(); }
        self.seen_by.insert(id.into(), Observation {
            session: app.session_id.clone(), target: self.target_app.clone(), mode: self.mode.clone(), seq, size: (w,h)
        });
    }

    pub(super) fn take_observation(&mut self, req: &Map<String, Value>, session: &str, step: &Line) -> Result<u32, ServiceError> {
        let fresh = || ServiceError::Forbidden("Observe the current screen first.".into());
        let seen = self.seen_by.remove(client(req)).ok_or_else(fresh)?;
        if seen.session != session || seen.mode != self.mode || seen.target != self.target_app
            || !self.active_session.as_ref().is_some_and(|a| a.owner && a.session_id == session)
            || step.on.iter().any(|p| !matches!(p, On::Place(x,y) if *x < seen.size.0 as f64 && *y < seen.size.1 as f64)) {
            return Err(fresh());
        }
        Ok(seen.seq)
    }
}

#[derive(serde::Deserialize)]
#[serde(tag="kind", rename_all="lowercase", deny_unknown_fields)]
enum Event {
    Move { x: u16, y: u16 },
    Click { x: u16, y: u16 },
    Drag { x: u16, y: u16, x2: u16, y2: u16 },
    Scroll { x: u16, y: u16, dx: i16, dy: i16 },
    Key { combo: String },
    Text { text: String },
}

pub(super) fn act(event: &Value) -> Result<Line, ServiceError> {
    let invalid = || ServiceError::BadRequest("Invalid native event.".into());
    let mut step = Line::default();
    let mut point = |x: u16, y: u16| step.on.push(On::Place(x.into(), y.into()));
    step.verb = match serde_json::from_value(event.clone()).map_err(|_| invalid())? {
        Event::Move {x,y} => { point(x,y); "move" }
        Event::Click {x,y} => { point(x,y); "click" }
        Event::Drag {x,y,x2,y2} => { point(x,y); point(x2,y2); "drag" }
        Event::Scroll {x,y,dx,dy} => { point(x,y); step.more = format!("{dx} {dy}"); "scroll" }
        Event::Key {combo} if combo.len() <= 100 && combo.split('+').all(|k| !k.is_empty() && k.bytes().all(|b| b.is_ascii_alphanumeric())) => {
            step.keys = line::keys(&combo);
            step.more = combo;
            "press"
        }
        Event::Text {text} if !text.is_empty() && text.chars().count() <= 2000 && !text.contains('\0') => {
            step.text = Some(text);
            "type"
        }
        _ => return Err(invalid()),
    }.into();
    Ok(step)
}
