//! What each AI on this computer is doing, told to the app about once a second while the app is there to hear it.
//!
//! `tool:actor-rows-from-ai-sessions` reads it and gives the words, which are always our own. This adds the process that
//! started each AI, so the app can find the window it lives in, and sends the list only when something in it changed.
//! What exactly one AI is doing (a file, its own sentence) is never sent: the owner's app asks for it, one AI at a time.

use crate::state::{ServiceError, ServiceState};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::Duration;

pub const EVENT: &str = "ais:doing";
const EVERY: Duration = Duration::from_millis(1000);

pub fn start(state: Arc<ServiceState>, shutdown: Arc<AtomicBool>) -> io::Result<JoinHandle<()>> {
    thread::Builder::new().name("xdive-ais-at-work".into()).spawn(move || {
        let mut told: Option<(usize, Vec<Value>)> = None;
        while !shutdown.load(Ordering::Acquire) {
            thread::sleep(EVERY);
            let listeners = state.ws_subscriber_count();
            // A moment can wait for a finished job with no app there.
            if listeners == 0 && !state.moments().waits_for(EVENT) {
                told = None;
                continue;
            }
            let rows = state.ais_at_work();
            // Somebody new hears the whole list too.
            if told.as_ref().is_some_and(|(n, before)| *n >= listeners && *before == rows) {
                continue;
            }
            state.broadcast_ws(&json!({ "type": EVENT, "rows": rows }));
            told = Some((listeners, rows));
        }
    })
}

impl ServiceState {
    /// One row for each AI at work, or that ended a moment ago. `pid` is the process that started its connection here.
    pub fn ais_at_work(&self) -> Vec<Value> {
        let chats = self.connected_chats();
        let names: Vec<&HashMap<String, String>> = chats.iter().map(|(_, names)| names).collect();
        let Ok(answer) = self.ask_what_ais_do(&json!({ "sessions": names })) else {
            return Vec::new();
        };
        let pids = pids_of(&chats);
        let mut rows = answer.get("rows").and_then(Value::as_array).cloned().unwrap_or_default();
        for row in &mut rows {
            let pid = ["session", "id"].iter().find_map(|key| pids.get(row.get(key)?.as_str()?)).copied();
            row["pid"] = pid.map_or(Value::Null, |pid| json!(pid));
        }
        rows
    }

    /// What stands in the record of the chat that has one of these names, or only what is new there since that mark. It is for the program
    /// that kept it, and nobody else gets it.
    pub(crate) fn record_of_chat(&self, names: &[String], letters: usize, since: Option<&str>) -> Option<Value> {
        if cfg!(test) { return None; }
        let ask = |name: &String| self.ask_the_records(&json!({ "record": name, "letters": letters, "since": since })).ok();
        names.iter().filter_map(ask).find(|record| record["program"].is_string())
    }

    /// Exactly what one AI is doing. For the owner's own app.
    pub fn about_ai(&self, id: &str) -> Result<Value, ServiceError> {
        let answer = self.ask_what_ais_do(&json!({ "about": id })).map_err(ServiceError::Internal)?;
        Ok(json!({ "ok": true, "ai": answer }))
    }
}

/// The process that holds an AI's connection. The id is made in `McpStdioConfig::default_from_env`.
pub fn pid_of_client(client: &str) -> Option<u32> {
    client.strip_prefix("mcp_rust_")?.split('#').next()?.rsplit_once('_')?.1.parse().ok()
}

/// Which process belongs to each session or thread, from the connections open now.
fn pids_of(chats: &[(String, HashMap<String, String>)]) -> HashMap<&str, u32> {
    chats
        .iter()
        .filter_map(|(client, names)| Some((pid_of_client(client)?, names)))
        .flat_map(|(pid, names)| names.values().map(move |name| (name.as_str(), pid)))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mcp_stdio::McpStdioConfig;

    #[test]
    fn a_connection_names_its_own_process() {
        let ours = McpStdioConfig::default_from_env().client_id;
        assert_eq!(pid_of_client(&ours), Some(std::process::id()));
        assert_eq!(pid_of_client(&format!("{ours}#ada")), Some(std::process::id()));
        for other in ["", "mcp_rust_", "mcp_rust_x", "mcp_rust_18_x", "agy:42", "proc:claude:77"] {
            assert_eq!(pid_of_client(other), None, "{other}");
        }
    }

    #[test]
    fn a_session_finds_its_process() {
        let chat = |client: &str, names: &[(&str, &str)]| (client.to_string(), names.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect());
        let chats = [chat("mcp_rust_1a_501", &[("SESSION", "s1"), ("THREAD", "t1")]), chat("other", &[("SESSION", "s2")])];
        let pids = pids_of(&chats);
        assert_eq!((pids.get("s1"), pids.get("t1"), pids.get("s2")), (Some(&501), Some(&501), None));
    }
}
