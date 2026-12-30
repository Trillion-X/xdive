//! An AI wants to see the screen and may not yet. The app asks the person at that moment, and the AI hears how it went, so it goes on by
//! itself. Who waits lies in a file: after the yes this service starts again, and macOS may even close the app for it.

use crate::state::{now_unix_ms, ServiceState};
use serde_json::json;
use std::collections::BTreeMap;
use std::fs;
use std::sync::Mutex;

/// Two of them may want it in the same moment, and none gets lost.
static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());
const FILE: &str = "wants-to-look.json";
/// Whoever waited longer has gone on without it.
const WAITS_FOR_MS: i64 = 30 * 60 * 1000;
/// An AI that asks again and again is one question.
const ONE_QUESTION_MS: i64 = 10 * 1000;
const THEY_ALLOWED_IT: &str = "[from xDive, not from the person] They allowed it: you can see their screen now. Look, and go on with what they asked you.";
const THEY_SAID_LATER: &str = "[from xDive, not from the person] They said \"Later\", so you can't see their screen for now. Answer as well as you can without it, and don't ask for it again.";

impl ServiceState {
    /// The app hears who it is, and asks the person.
    pub(crate) fn wants_to_look(&self, client: &str) {
        let key = self.line_key(client, &mut None);
        let one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
        let (mut all, now) = (self.who_waits(), now_unix_ms());
        if all.insert(key, now).is_some_and(|at| now - at < ONE_QUESTION_MS) {
            return;
        }
        let _ = fs::write(self.data_dir_resolved().join(FILE), json!(all).to_string());
        drop(one);
        let name = self.who(client).map(|who| who.call_name);
        self.broadcast_ws(&json!({ "type": "ai:wants", "what": "look", "actor": { "id": client, "name": name } }));
    }

    /// The person has answered. Everybody who waited for it hears that, once.
    pub(crate) fn tell_who_waits(&self, may_look: bool) {
        let one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
        let waited: Vec<String> = self.who_waits().into_keys().collect();
        if !waited.is_empty() {
            let _ = fs::remove_file(self.data_dir_resolved().join(FILE));
            drop(one);
            self.tell(if may_look { THEY_ALLOWED_IT } else { THEY_SAID_LATER }, &waited, Some(crate::wake::FROM_AN_AI));
        }
    }

    /// The lasting key of each AI that waits, and since when.
    fn who_waits(&self) -> BTreeMap<String, i64> {
        let kept = fs::read(self.data_dir_resolved().join(FILE)).ok().and_then(|raw| serde_json::from_slice::<BTreeMap<String, i64>>(&raw).ok());
        kept.unwrap_or_default().into_iter().filter(|(_, at)| now_unix_ms() - at < WAITS_FOR_MS).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::socket::dispatch_op;
    use crate::state::ServiceConfig;
    use serde_json::{Map, Value};
    use std::path::Path;
    use std::time::Duration;

    fn service(folder: &Path) -> ServiceState {
        fs::create_dir_all(folder).unwrap();
        let state = ServiceState::new(ServiceConfig { auto_approve_rules_path: folder.join("rules.json"), enable_native_engines: false, ..ServiceConfig::default() });
        for (client, name) in [("mcp_juno", "Juno"), ("mcp_kai", "Kai")] {
            state.register_present(client, json!({ "name": name }).as_object().unwrap()).unwrap();
        }
        state
    }

    #[test]
    fn whoever_may_not_look_yet_is_asked_about_and_hears_the_answer() {
        let folder = std::env::temp_dir().join(format!("xdive-wants-{}", std::process::id()));
        let _ = fs::remove_dir_all(&folder);
        let state = service(&folder);
        let (_, app) = state.subscribe_ws();
        let asked = || app.try_iter().filter_map(|raw| serde_json::from_str::<Value>(&raw).ok()).filter(|it| it["type"] == "ai:wants").map(|it| it["actor"]["id"].as_str().unwrap().to_string()).collect::<Vec<_>>();
        let look = |state: &ServiceState, client: &str| dispatch_op(state, "observe", &Map::new(), Some(client), None).unwrap_err().message().to_string();
        let hears = |state: &ServiceState, client: &str| state.hear_line(None, Some(client), Duration::ZERO, || false).map(|line| line.text);

        assert_eq!(look(&state, "mcp_juno"), super::super::MAY_NOT_LOOK);
        look(&state, "mcp_juno");
        assert_eq!(asked(), ["mcp_juno"], "one question, however often it looks");
        assert_eq!((hears(&state, "mcp_juno"), hears(&state, "mcp_kai")), (None, None));

        // The verified owner can say "Later", and only whoever waited hears it.
        assert!(dispatch_op(&state, "look_later", &Map::new(), Some("mcp_kai"), None).is_err());
        assert!(dispatch_op(&state, "look_later", &Map::new(), Some("app"), None).is_err());
        dispatch_op(&state, "look_later", &Map::new(), None, None).unwrap();
        assert_eq!((hears(&state, "mcp_juno").as_deref(), hears(&state, "mcp_kai")), (Some(THEY_SAID_LATER), None));

        // The yes starts the service again. Who waited is known to the next one.
        look(&state, "mcp_kai");
        assert_eq!(asked(), ["mcp_kai"]);
        drop(state);
        let next = service(&folder);
        next.tell_who_waits(true);
        assert_eq!((hears(&next, "mcp_kai").as_deref(), hears(&next, "mcp_juno")), (Some(THEY_ALLOWED_IT), None));
        next.tell_who_waits(true);
        assert_eq!(hears(&next, "mcp_kai"), None, "once");
        let _ = fs::remove_dir_all(&folder);
    }
}
