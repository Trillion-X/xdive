//! An AI that lives in here, a live voice or the quick half of a chat, comes through the same door as every other AI. So it has
//! the same tools with the same words, may do what the person lets an AI do, and goes by the name of the chat it talks for.

use crate::mcp_stdio::{dispatch_tool_call, handle_jsonrpc_message, McpSessionContext, McpStdioConfig};
use crate::state::DaemonState;
use serde_json::{json, Map, Value};
use std::sync::{Arc, Weak};

/// Named like an AI's connection, so that nobody takes it for the person (`surfaces_party::is_an_ai`).
const CONNECTION: &str = "mcp_within_";

/// Is this the connection of an AI that lives in here? It is no row of its own: it speaks for a chat that has one.
pub(crate) fn is_one(client: &str) -> bool {
    client.starts_with(CONNECTION)
}

pub(crate) struct Within {
    state: Weak<DaemonState>,
    door: McpSessionContext,
}

impl Within {
    /// It talks for the chat with this lasting key from now on, until it is dropped.
    pub(crate) fn talks_for(state: &Arc<DaemonState>, key: &str) -> Self {
        let client = format!("{CONNECTION}{}", &crate::state::sha256_hex(key.as_bytes())[..12]);
        if state.identities().get_identity(key).is_some() {
            let _ = state.identities().register_alias(key, &format!("client:{client}"), "connection");
            state.seat_chat(&client, None, None, None);
        }
        let door = McpSessionContext::new(McpStdioConfig {
            socket_path: state.socket_path().to_path_buf(),
            token: state.config().token.clone(),
            client_id: client,
            hold_present: false,
            where_map: json!({}),
        });
        Self { state: Arc::downgrade(state), door }
    }

    /// A message as any program sends it that speaks MCP.
    pub(crate) fn answers(&self, message: &Value) -> Option<Value> {
        handle_jsonrpc_message(message, &mut self.door.clone())
    }

    /// One tool, for a voice that has a wire of its own. What comes back is in words, and says whether it worked.
    pub(crate) fn does(&self, tool: &str, asks: &Map<String, Value>) -> (String, bool) {
        let said = dispatch_tool_call(&self.door, tool, asks);
        let words: Vec<&str> = said["content"].as_array().into_iter().flatten().filter_map(|part| part["text"].as_str()).collect();
        (words.join("\n"), said["isError"] != true)
    }
}

impl Drop for Within {
    fn drop(&mut self) {
        let Some(state) = self.state.upgrade() else { return };
        state.leave_the_list(&self.door.config.client_id);
        state.identities().forget_alias(&format!("client:{}", self.door.config.client_id));
    }
}
