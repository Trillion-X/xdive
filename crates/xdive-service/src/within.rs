//! An AI that lives in here, a live voice or the quick half of a chat, comes through the same door as every other AI. So it has
//! the same tools with the same words, may do what the person lets an AI do, and goes by the name of the chat it talks for.

use crate::mcp_stdio::{handle_jsonrpc_message, McpSessionContext, McpStdioConfig};
use crate::shared_tools::{run_tool, ToolCaller, ToolRunOutcome};
use crate::state::ServiceState;
use serde_json::{json, Map, Value};
use std::sync::{Arc, Weak};

/// Reserved for connections made inside this process.
const CONNECTION: &str = "conversation:";

/// Is this the connection of an AI that lives in here? It is no row of its own: it speaks for a chat that has one.
pub(crate) fn is_one(client: &str) -> bool {
    client.starts_with(CONNECTION)
}

pub(crate) struct Within {
    state: Weak<ServiceState>,
    actor_key: String,
    door: McpSessionContext,
}

impl Within {
    /// It talks for the chat with this lasting key from now on, until it is dropped.
    pub(crate) fn talks_for(state: &Arc<ServiceState>, key: &str) -> Self {
        let client = format!("{CONNECTION}{}", &crate::state::sha256_hex(key.as_bytes())[..12]);
        if state.identities().get_identity(key).is_some() {
            let _ = state.identities().register_alias(key, &format!("client:{client}"), "connection");
            state.seat_chat(&client, None, None, None);
        }
        let door = McpSessionContext::new(McpStdioConfig {
            socket_path: state.socket_path().to_path_buf(),
            data_dir: Some(state.data_dir_resolved()),
            token: state.config().token.clone(),
            client_id: client,
            hold_present: false,
            where_map: json!({}),
        });
        Self { state: Arc::downgrade(state), actor_key: key.to_string(), door }
    }

    pub(crate) fn caller(&self) -> ToolCaller {
        ToolCaller {
            client_id: Some(self.door.config.client_id.clone()),
            actor_key: Some(self.actor_key.clone()),
            kind: self.door.client_kind.clone().or_else(|| Some("within".to_string())),
            we_run_it: true,
            turn_number: None,
            action_turn: None,
            allowed_tool_globs: None,
            denied_tool_globs: crate::shared_tools::desktop_tool_denials(
                crate::computer_rpc::desks::are_on_in(&self.door.config.data_dir_resolved()),
            ),
        }
    }

    /// A message as any program sends it that speaks MCP.
    pub(crate) fn answers(&self, message: &Value) -> Option<Value> {
        handle_jsonrpc_message(message, &mut self.door.clone())
    }

    pub(crate) fn run_outcome_with_turn(
        &self,
        tool: &str,
        asks: &Value,
        turn_number: Option<u64>,
    ) -> ToolRunOutcome {
        let Some(state) = self.state.upgrade() else {
            return ToolRunOutcome {
                tool_name: tool.to_string(),
                ok: false,
                is_error: true,
                is_policy_denial: false,
                parts: vec![crate::shared_tools::ContentPart::Text(
                    "xDive stopped before this tool could run.".to_string(),
                )],
                raw_value: json!({ "ok": false, "error": "service_stopped" }),
                coerce_us: 0,
                run_ms: 0,
            };
        };
        let mut caller = self.caller();
        caller.turn_number = turn_number;
        state.touch_client(&self.door.config.client_id, caller.kind.as_deref(), None);
        run_tool(&state, &caller, tool, asks)
    }

    /// Run any tool through the shared in-process gate, preserving structured text/image parts and denial status.
    pub(crate) fn run_outcome(&self, tool: &str, asks: &Value) -> ToolRunOutcome {
        let Some(state) = self.state.upgrade() else { return self.run_outcome_with_turn(tool, asks, None) };
        let caller = self.caller();
        state.touch_client(&self.door.config.client_id, caller.kind.as_deref(), None);
        crate::shared_tools::for_model(&state, &caller, tool, asks)
    }

    /// One tool, for a voice that has a wire of its own. What comes back is in words, and says whether it worked.
    pub(crate) fn does(&self, tool: &str, asks: &Map<String, Value>) -> (String, bool) {
        let outcome = self.run_outcome_with_turn(tool, &Value::Object(asks.clone()), None);
        (outcome.joined_text(), outcome.ok)
    }
}

impl Drop for Within {
    fn drop(&mut self) {
        let Some(state) = self.state.upgrade() else { return };
        state.leave_the_list(&self.door.config.client_id);
        state.identities().forget_alias(&format!("client:{}", self.door.config.client_id));
    }
}
