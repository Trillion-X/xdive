//! Pattern 1: Structured Error Taxonomy for `screen-ops-gate`.
//!
//! Every error carries a stable machine-readable code (`E1xxx`..`E5xxx`),
//! retryability/fatality classification, actionable remediation, and optional
//! structured JSON context.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fmt;

/// Stable error categories for screen operation safety gates.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ScreenOpsErrorCode {
    // 1xxx: Initialization & Policy Config
    ConfigIoError,
    ConfigParseError,
    ConfigValidationError,

    // 2xxx: No-Global-Input & AX Safety Policy
    GlobalInputForbidden,
    UnknownIsolationMode,
    UnknownCandidate,
    CandidateRejectedGlobalInput,
    GlobalCoordinateClickExcluded,
    AxBackendUnavailable,

    // 3xxx: Bounded Fault-to-Patch RL Oracle Loop
    CodeAdoptionForbidden,
    UnconfirmedFootprintClaim,
    UnknownFaultClass,
    PatchAttemptBudgetExhausted,
    MissingOracleVerdict,
    RollbackNotAvailable,

    // 4xxx: Input / Contract / Escalation Integrity
    InvalidInputData,
    MissingFrameMapping,
    UnknownKeyName,
    TypeLimitExceeded,
    KillSwitchStopped,

    // 5xxx: Persistence & Digest Integrity
    StoreIoError,
    StoreCorruptionError,
    DigestMismatch,
}

/// Structured machine-readable error for all `screen-ops-gate` operations.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScreenOpsError {
    pub code: ScreenOpsErrorCode,
    pub policy_code: String,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub remediation: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context: Option<Value>,
}

impl ScreenOpsError {
    pub fn new(
        code: ScreenOpsErrorCode,
        policy_code: impl Into<String>,
        message: impl Into<String>,
    ) -> Self {
        let remediation = Some(default_remediation(code).to_string());
        Self {
            code,
            policy_code: policy_code.into(),
            message: message.into(),
            remediation,
            context: None,
        }
    }

    pub fn with_context(mut self, context: Value) -> Self {
        self.context = Some(context);
        self
    }

    pub fn with_remediation(mut self, remediation: impl Into<String>) -> Self {
        self.remediation = Some(remediation.into());
        self
    }

    /// Stable machine-readable error code string (SSOT).
    pub fn code_string(&self) -> &'static str {
        match self.code {
            ScreenOpsErrorCode::ConfigIoError => "E1001",
            ScreenOpsErrorCode::ConfigParseError => "E1002",
            ScreenOpsErrorCode::ConfigValidationError => "E1003",
            ScreenOpsErrorCode::GlobalInputForbidden => "E2001",
            ScreenOpsErrorCode::UnknownIsolationMode => "E2002",
            ScreenOpsErrorCode::UnknownCandidate => "E2003",
            ScreenOpsErrorCode::CandidateRejectedGlobalInput => "E2004",
            ScreenOpsErrorCode::GlobalCoordinateClickExcluded => "E2005",
            ScreenOpsErrorCode::AxBackendUnavailable => "E2006",
            ScreenOpsErrorCode::CodeAdoptionForbidden => "E3001",
            ScreenOpsErrorCode::UnconfirmedFootprintClaim => "E3002",
            ScreenOpsErrorCode::UnknownFaultClass => "E3003",
            ScreenOpsErrorCode::PatchAttemptBudgetExhausted => "E3004",
            ScreenOpsErrorCode::MissingOracleVerdict => "E3005",
            ScreenOpsErrorCode::RollbackNotAvailable => "E3006",
            ScreenOpsErrorCode::InvalidInputData => "E4001",
            ScreenOpsErrorCode::MissingFrameMapping => "E4002",
            ScreenOpsErrorCode::UnknownKeyName => "E4003",
            ScreenOpsErrorCode::TypeLimitExceeded => "E4004",
            ScreenOpsErrorCode::KillSwitchStopped => "E4005",
            ScreenOpsErrorCode::StoreIoError => "E5001",
            ScreenOpsErrorCode::StoreCorruptionError => "E5002",
            ScreenOpsErrorCode::DigestMismatch => "E5003",
        }
    }

    /// Whether a transient retry could succeed without changing policy or inputs.
    pub fn is_retryable(&self) -> bool {
        matches!(
            self.code,
            ScreenOpsErrorCode::ConfigIoError | ScreenOpsErrorCode::StoreIoError
        )
    }

    /// Whether this error represents a hard fail-closed safety or integrity stop.
    pub fn is_fatal(&self) -> bool {
        matches!(
            self.code,
            ScreenOpsErrorCode::GlobalInputForbidden
                | ScreenOpsErrorCode::CandidateRejectedGlobalInput
                | ScreenOpsErrorCode::GlobalCoordinateClickExcluded
                | ScreenOpsErrorCode::CodeAdoptionForbidden
                | ScreenOpsErrorCode::PatchAttemptBudgetExhausted
                | ScreenOpsErrorCode::KillSwitchStopped
                | ScreenOpsErrorCode::StoreCorruptionError
                | ScreenOpsErrorCode::DigestMismatch
        )
    }

    pub fn remediation(&self) -> Option<&str> {
        self.remediation.as_deref()
    }
}

fn default_remediation(code: ScreenOpsErrorCode) -> &'static str {
    match code {
        ScreenOpsErrorCode::ConfigIoError => "Verify policy JSON file path and read permissions.",
        ScreenOpsErrorCode::ConfigParseError => "Fix invalid JSON syntax in policy DATA file.",
        ScreenOpsErrorCode::ConfigValidationError => "Ensure policy bounds and required DATA fields satisfy schema invariants.",
        ScreenOpsErrorCode::GlobalInputForbidden => "Use window_scoped_ax_action, headless_browser_cdp, or virtual_display_sandbox instead of global HID injection.",
        ScreenOpsErrorCode::UnknownIsolationMode => "Select an isolation_mode declared in read-data/no-global-input-policy.json.",
        ScreenOpsErrorCode::UnknownCandidate => "Register the candidate verdict in the no-global-input ledger before checking host run eligibility.",
        ScreenOpsErrorCode::CandidateRejectedGlobalInput => "Keep candidate as paper_comparison_only or isolate inside a sandboxed virtual display.",
        ScreenOpsErrorCode::GlobalCoordinateClickExcluded => "Invoke AXPress with a live accessibility ref and allow_coordinate_fallback=false.",
        ScreenOpsErrorCode::AxBackendUnavailable => "Bind a live OS AXPress callback (e.g., signed XdiveClient/AX.swift + Executor.swift); fake FFI simulation is forbidden.",
        ScreenOpsErrorCode::CodeAdoptionForbidden => "Implement the carried idea cleanly from first principles; do not copy upstream code.",
        ScreenOpsErrorCode::UnconfirmedFootprintClaim => "Measure actual artifact footprint and reconcile within max_footprint_ratio_tolerance.",
        ScreenOpsErrorCode::UnknownFaultClass => "Declare the fault class in read-data/fault-to-patch-oracle-policy.json before recording attempts.",
        ScreenOpsErrorCode::PatchAttemptBudgetExhausted => "Halt automated patching and escalate the episode to the Coordinator or human reviewer.",
        ScreenOpsErrorCode::MissingOracleVerdict => "Run the deterministic live oracle check and pass its verdict with the patch attempt.",
        ScreenOpsErrorCode::RollbackNotAvailable => "No clean checkpoint exists to roll back to in this episode.",
        ScreenOpsErrorCode::InvalidInputData => "Pass finite, non-NaN, in-range input values.",
        ScreenOpsErrorCode::MissingFrameMapping => "Capture a valid frame mapping before planning pointer coordinates.",
        ScreenOpsErrorCode::UnknownKeyName => "Use canonical key names or aliases defined in the cross-platform key table.",
        ScreenOpsErrorCode::TypeLimitExceeded => "Split typed text into chunks within the backend max_type_chars limit.",
        ScreenOpsErrorCode::KillSwitchStopped => "Release held inputs and wait for operator reset before executing further actions.",
        ScreenOpsErrorCode::StoreIoError => "Verify store directory permissions and available disk space.",
        ScreenOpsErrorCode::StoreCorruptionError => "Restore ledger store from backup or re-initialize from DATA policy.",
        ScreenOpsErrorCode::DigestMismatch => "Refuse tampered trajectory/ledger store and investigate digest divergence.",
    }
}

impl fmt::Display for ScreenOpsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{}:{}] {}", self.code_string(), self.policy_code, self.message)
    }
}

impl std::error::Error for ScreenOpsError {}

pub type Result<T> = std::result::Result<T, ScreenOpsError>;
