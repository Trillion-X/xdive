//! Zero-bypass tool policy gate matching `libaction_gate.dylib` (`evaluate_tool_policy_json`).
//!
//! Monotonic fail-closed composition: `off > ask > auto`.
//! Zero hardcoded tool enums; all decisions operate over open DATA strings.

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Open 3-state verdict strings matching `libaction_gate.dylib`:
/// - `"auto"`: approved for immediate execution
/// - `"ask"`: requires human confirmation (suspends cleanly via Decision card)
/// - `"off"`: hard-denied, never executes
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ToolPolicyVerdict {
    pub decision: String,
    #[serde(default)]
    pub matched_rule_id: Option<String>,
    #[serde(default)]
    pub reason: String,
    #[serde(default)]
    pub confirmation_tier: String,
    #[serde(default)]
    pub elapsed_us: u64,
    #[serde(default)]
    pub budget_remaining: Value,
}

impl ToolPolicyVerdict {
    pub fn auto(reason: impl Into<String>, elapsed_us: u64) -> Self {
        Self {
            decision: "auto".to_string(),
            matched_rule_id: None,
            reason: reason.into(),
            confirmation_tier: "standard".to_string(),
            elapsed_us,
            budget_remaining: Value::Null,
        }
    }

    pub fn ask(
        reason: impl Into<String>,
        confirmation_tier: impl Into<String>,
        elapsed_us: u64,
    ) -> Self {
        Self {
            decision: "ask".to_string(),
            matched_rule_id: None,
            reason: reason.into(),
            confirmation_tier: confirmation_tier.into(),
            elapsed_us,
            budget_remaining: Value::Null,
        }
    }

    pub fn off(reason: impl Into<String>, elapsed_us: u64) -> Self {
        Self {
            decision: "off".to_string(),
            matched_rule_id: None,
            reason: reason.into(),
            confirmation_tier: "standard".to_string(),
            elapsed_us,
            budget_remaining: Value::Null,
        }
    }

    pub fn normalized_decision(&self) -> &'static str {
        match self.decision.trim().to_ascii_lowercase().as_str() {
            "auto" | "allow" | "allow_auto" => "auto",
            "off" | "deny" | "deny_off" => "off",
            _ => "ask", // Fail closed on unknown verdicts!
        }
    }

    pub fn is_auto(&self) -> bool {
        self.normalized_decision() == "auto"
    }

    pub fn is_ask(&self) -> bool {
        self.normalized_decision() == "ask"
    }

    pub fn is_off(&self) -> bool {
        self.normalized_decision() == "off"
    }
}

/// Monotonic fail-closed rank (`off > ask > auto`).
pub fn decision_rank(decision: &str) -> u8 {
    match decision.trim().to_ascii_lowercase().as_str() {
        "auto" | "allow" | "allow_auto" => 0,
        "ask" | "confirm" | "ask_confirm" => 1,
        _ => 2, // "off" / "deny" / unknown -> fail closed
    }
}

/// Combine two policy decisions monotonically (`off > ask > auto`).
pub fn combine_decisions<'a>(a: &'a str, b: &'a str) -> &'static str {
    match decision_rank(a).max(decision_rank(b)) {
        0 => "auto",
        1 => "ask",
        _ => "off",
    }
}

/// Request sent to `ToolPolicyGate` (serializes directly to `libaction_gate.dylib` `ToolPolicyRequest`).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ToolPolicyEvalRequest {
    pub actor: String,
    pub tool: String,
    pub verb: String,
    pub cost_usd: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub availability_state: Option<String>,
    #[serde(default)]
    pub taint_sources: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub speaker_verified: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub speaker_similarity: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub approval_grant_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scope: Option<String>,
    /// Optional raw tool arguments (used for secondary command/action_gate evaluation).
    #[serde(default)]
    pub arguments: Value,
    #[serde(default)]
    pub mutating: bool,
}

/// Pluggable zero-bypass policy gate. Every Coordinator tool invocation MUST pass through this.
pub trait ToolPolicyGate: Send + Sync {
    fn evaluate(&self, req: &ToolPolicyEvalRequest) -> ToolPolicyVerdict;
}

/// Safe fail-closed default gate when no native `libaction_gate.dylib` is wired:
/// allows strictly read-only non-mutating tools, requires confirmation (`ask`) for mutating tools,
/// and denies untrusted tainted privileged verbs without verified speaker auth.
pub struct FailClosedDefaultGate;

impl ToolPolicyGate for FailClosedDefaultGate {
    fn evaluate(&self, req: &ToolPolicyEvalRequest) -> ToolPolicyVerdict {
        if let Some(ref avail) = req.availability_state {
            let low = avail.trim().to_ascii_lowercase();
            if (low == "dnd" || low == "lock") && req.mutating {
                return ToolPolicyVerdict::off(
                    format!("blocked while availability_state={low}"),
                    1,
                );
            }
        }
        if !req.taint_sources.is_empty() && req.mutating {
            let verified = req.speaker_verified.unwrap_or(false);
            if !verified {
                return ToolPolicyVerdict::off(
                    "mutating tool blocked under untrusted taint without verified speaker",
                    1,
                );
            }
        }
        if req.mutating {
            ToolPolicyVerdict::ask(
                format!("mutating tool '{}' requires confirmation", req.tool),
                "standard",
                1,
            )
        } else {
            ToolPolicyVerdict::auto("read_only tool allowed", 1)
        }
    }
}

/// Test-only gate allowing all tools unless explicitly denied in `denied_tools` or `ask_tools`.
pub struct ConfigurableTestGate {
    pub denied_tools: Vec<String>,
    pub ask_tools: Vec<String>,
    pub eval_count: std::sync::atomic::AtomicU64,
}

impl ConfigurableTestGate {
    pub fn allow_all() -> Self {
        Self {
            denied_tools: Vec::new(),
            ask_tools: Vec::new(),
            eval_count: std::sync::atomic::AtomicU64::new(0),
        }
    }

    pub fn count(&self) -> u64 {
        self.eval_count.load(std::sync::atomic::Ordering::Acquire)
    }
}

impl ToolPolicyGate for ConfigurableTestGate {
    fn evaluate(&self, req: &ToolPolicyEvalRequest) -> ToolPolicyVerdict {
        self.eval_count
            .fetch_add(1, std::sync::atomic::Ordering::AcqRel);
        if self
            .denied_tools
            .iter()
            .any(|t| t.eq_ignore_ascii_case(&req.tool))
        {
            return ToolPolicyVerdict::off(format!("denied by policy: {}", req.tool), 1);
        }
        if self
            .ask_tools
            .iter()
            .any(|t| t.eq_ignore_ascii_case(&req.tool))
        {
            return ToolPolicyVerdict::ask(
                format!("approval required for {}", req.tool),
                "standard",
                1,
            );
        }
        ToolPolicyVerdict::auto("allowed by test gate", 1)
    }
}
