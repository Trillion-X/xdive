//! `cursor`: changes how cursors look on the person's screen, because they asked an AI for it. What there is to choose, and every
//! word about it, is the app's. Here is only who asks, and where the thing is that a cursor is to stand at.

use super::line::{error, On};
use super::marks::{things, Where};
use super::things::Asking;
use super::{client, shown_as, signs, who, ComputerRpcHub, NEXT_CMD_SEQ, NOT_OPEN};
use crate::look_up::For;
use crate::state::{DaemonError, DaemonState};
use crate::target_resolver::load_target_resolver_policy;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::sync::atomic::Ordering;
use std::time::Duration;

/// How long the app may take to say what it changed.
const MAY_TAKE: Duration = Duration::from_secs(5);

/// What an AI can say about cursors, as the app gets it.
#[derive(Deserialize, Serialize)]
struct Change {
    who: Option<Vec<String>>,
    but: Option<Vec<String>>,
    show: Option<String>,
    size: Option<f64>,
    parts: Option<Vec<String>>,
    things: Option<bool>,
    #[serde(rename(deserialize = "when"))]
    moves: Option<BTreeMap<String, String>>,
    play: Option<String>,
}

impl Change {
    fn read(req: &Map<String, Value>) -> Result<Self, String> {
        let mut said = req.clone();
        for several in ["who", "but", "parts"] {
            if let Some(one) = said.get_mut(several).filter(|value| value.is_string()) {
                *one = json!([one.take()]);
            }
        }
        serde_json::from_value(Value::Object(said)).map_err(|why| format!("Nothing was changed: {why}."))
    }
}

impl ComputerRpcHub {
    /// `cursor`: `{who?, but?, show?, size?, parts?, things?, at?, when?, play?}`. The app does it, and its own words come back.
    pub fn op_cursor(&self, state: &DaemonState, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let no = DaemonError::BadRequest;
        if !self.has_active_session() {
            return Err(no(NOT_OPEN.to_string()));
        }
        let who = who(req);
        if let Some((_, rule)) = crate::owner_rules::check(state, &signs(state, req), &[], "cursor", "").filter(|(decision, _)| decision == "off") {
            return Err(no(format!("Nothing was changed, because the person has a rule: {rule}.")));
        }
        let mut ask = json!(Change::read(req).map_err(no)?);
        match things(req.get("at")).map_err(no)?.first() {
            Some(Where::Thing(On::Name(back))) if back == "back" => ask["back"] = json!(true),
            Some(Where::Thing(on)) => {
                self.may_look()?;
                let policy = load_target_resolver_policy();
                ask["at"] = json!(self.corner(Asking { state, who: &who, policy: &policy }, on).map_err(no)?);
            }
            _ => {}
        }
        let id = format!("c_{:012}", NEXT_CMD_SEQ.fetch_add(1, Ordering::Relaxed));
        (ask["cmd_id"], ask["by"]) = (json!(id), json!(shown_as(state, &who)));
        let answer = self.ask_app(client(req), "cursor.change", &id, ask, MAY_TAKE);
        match answer["observed"]["says"].as_str() {
            Some(says) if answer["ok"] == true => Ok(json!(says)),
            Some(why) => Err(no(why.to_string())),
            None => Err(no(format!("Nothing was changed: {}.", error(answer["error"].as_str().unwrap_or("no_answer"))))),
        }
    }

    /// The bottom right corner of a thing: a cursor there points at it and covers nothing of it.
    fn corner(&self, by: Asking, on: &On) -> Result<[f64; 2], String> {
        if let On::Place(x, y) = on {
            return Ok([*x, *y]);
        }
        let (wanted, want) = (self.wanted(by.who, on)?, For::Mark { words_first: false });
        let list = self.things_with(Some("*"), by.policy, |list| wanted.is_in(list, None, want, by.policy));
        let found = self.find_in(by, &wanted, None, want, list.as_ref()).map_err(|no| no.said)?;
        let (x, y) = found.thing.map_or((found.x + found.w / 2, found.y + found.h / 2), |el| (el.x + el.w, el.y + el.h));
        Ok([x.into(), y.into()])
    }
}
