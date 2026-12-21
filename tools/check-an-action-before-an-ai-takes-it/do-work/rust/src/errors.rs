//! Pattern 1: Structured Error Taxonomy for `action-gate`.
//!
//! Machine-readable, classifiable (`is_retryable`, `is_fatal`), and self-documenting
//! (`code_string`, `remediation`, structured `context`) errors across all safety gates.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum SafetyErrorCode {
    // 1xxx: Initialization & configuration
    ConfigInvalid,
    ConfigLoadFailed,
    InvalidInput,

    // 2xxx: Authorization, grants, payment & approval authority
    InventedApprovalDetected,
    PaymentApprovalRefused,
    EgressForbidden,

    // 3xxx: Acting lock & pre-action constraints
    AgentActing,
    LockUnavailable,
    AppNotAllowed,
    KillSwitchStopped,

    // 4xxx: Existing owner, splinter workflow & security audit gates
    MissingSearchReceipt,
    StaleSearchReceipt,
    IncompleteSearchScope,
    DuplicateExistingOwner,
    SplinterWorkflowDetected,
    MissingCanonicalId,
    AuditUnknownMethod,
    AuditMissingTargetPath,
    AuditUnrecognizedSeverity,

    // 5xxx: Decision providers & RLCD ONNX inference
    RlcdUnavailable,
    RlcdMalformedOutput,
    MalformedDecision,
    ProviderUnknown,
    ProviderUnavailable,
    ProviderTransientHttp,
    ProviderAuthMissing,
    ProviderBudgetExhausted,

    // 6xxx: Storage & IO
    IoError,
    SerializationError,
}

impl SafetyErrorCode {
    /// Stable machine-readable error code string (SSOT).
    pub fn code_string(self) -> &'static str {
        match self {
            Self::ConfigInvalid => "E1001",
            Self::ConfigLoadFailed => "E1002",
            Self::InvalidInput => "E1003",

            Self::InventedApprovalDetected => "E2001",
            Self::PaymentApprovalRefused => "E2002",
            Self::EgressForbidden => "E2003",

            Self::AgentActing => "E3001",
            Self::LockUnavailable => "E3002",
            Self::AppNotAllowed => "E3003",
            Self::KillSwitchStopped => "E3004",

            Self::MissingSearchReceipt => "E4001",
            Self::StaleSearchReceipt => "E4002",
            Self::IncompleteSearchScope => "E4003",
            Self::DuplicateExistingOwner => "E4004",
            Self::SplinterWorkflowDetected => "E4005",
            Self::MissingCanonicalId => "E4006",
            Self::AuditUnknownMethod => "E4007",
            Self::AuditMissingTargetPath => "E4008",
            Self::AuditUnrecognizedSeverity => "E4009",

            Self::RlcdUnavailable => "E5001",
            Self::RlcdMalformedOutput => "E5002",
            Self::MalformedDecision => "E5003",
            Self::ProviderUnknown => "E5004",
            Self::ProviderUnavailable => "E5005",
            Self::ProviderTransientHttp => "E5006",
            Self::ProviderAuthMissing => "E5007",
            Self::ProviderBudgetExhausted => "E5008",

            Self::IoError => "E6001",
            Self::SerializationError => "E6002",
        }
    }

    pub fn is_retryable(self) -> bool {
        matches!(
            self,
            Self::AgentActing | Self::ProviderTransientHttp | Self::ProviderUnavailable
        )
    }

    pub fn is_fatal(self) -> bool {
        matches!(
            self,
            Self::ConfigInvalid
                | Self::ConfigLoadFailed
                | Self::LockUnavailable
                | Self::KillSwitchStopped
                | Self::RlcdMalformedOutput
                | Self::MalformedDecision
        )
    }

    pub fn default_remediation(self) -> &'static str {
        match self {
            Self::ConfigInvalid => "Fix the invalid field in read-data/*.json and re-validate.",
            Self::ConfigLoadFailed => "Ensure the read-data/*.json policy file exists and contains valid UTF-8 JSON.",
            Self::InvalidInput => "Provide valid finite, well-formed parameters matching the request schema.",
            Self::InventedApprovalDetected => "Remove invented approval text or cite a registered record:use-grant:/record:payment-approval:/record:team-grant: row.",
            Self::PaymentApprovalRefused => "Obtain an explicit owner-issued payment approval grant (approval_kind='payment') covering amount and target.",
            Self::EgressForbidden => "Choose an allow-listed provider/decider or a local/loopback provider.",
            Self::AgentActing => "Wait for the current acting run to finish or stop it before retrying.",
            Self::LockUnavailable => "Ensure the lock directory is writable and accessible before acting.",
            Self::AppNotAllowed => "Add the target app to the actor's per_app_allow_list in read-data/acting-lock.json.",
            Self::KillSwitchStopped => "Clear the stop-everything kill switch explicitly before resuming actions.",
            Self::MissingSearchReceipt => "Run search_existing across tools, skills, and workflows before writing new code.",
            Self::StaleSearchReceipt => "Re-run search_existing to refresh the expired or out-of-date catalog receipt.",
            Self::IncompleteSearchScope => "Include all required catalog scopes (tools, skills, workflows) in search_existing.",
            Self::DuplicateExistingOwner => "Extend the colliding existing owner or supply a valid extension_justification (>=12 chars).",
            Self::SplinterWorkflowDetected => "Extend the canonical workflow owner instead of registering a splinter copy.",
            Self::MissingCanonicalId => "Provide non-empty workflow_id and job_slug fields.",
            Self::AuditUnknownMethod => "Select a method ID declared in read-data/security-audit-phase-comparison.json.",
            Self::AuditMissingTargetPath => "Pass an existing repository directory path for auditing.",
            Self::AuditUnrecognizedSeverity => "Use one of critical, high, medium, or low for static detector severities.",
            Self::RlcdUnavailable => "Install local RLCD ONNX weights/tokenizer or fall back fail-closed to LocalDecider.",
            Self::RlcdMalformedOutput => "Do not fall back to allow; escalate to human confirmation and inspect model weights.",
            Self::MalformedDecision => "Do not downgrade to offline allow; escalate to human confirmation.",
            Self::ProviderUnknown => "Register the provider descriptor in read-data/decision-providers.json.",
            Self::ProviderUnavailable => "Check provider connectivity or configure fallback providers in Try-In-Order chain.",
            Self::ProviderTransientHttp => "Retry with backoff or advance to the next provider in the ordered chain.",
            Self::ProviderAuthMissing => "Configure the provider's API key via the secrets vault or environment.",
            Self::ProviderBudgetExhausted => "Increase max_attempts/budget_usd or promote a cheaper local provider earlier in the chain.",
            Self::IoError => "Check filesystem permissions, disk space, and target path validity.",
            Self::SerializationError => "Ensure JSON payloads contain only finite numbers and valid UTF-8 strings.",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SafetyError {
    pub code: SafetyErrorCode,
    pub code_str: String,
    pub reason_code: String,
    pub message: String,
    pub retryable: bool,
    pub fatal: bool,
    pub remediation: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context: Option<Value>,
}

impl SafetyError {
    pub fn new(
        code: SafetyErrorCode,
        reason_code: impl Into<String>,
        message: impl Into<String>,
    ) -> Self {
        Self {
            code,
            code_str: code.code_string().to_string(),
            reason_code: reason_code.into(),
            message: message.into(),
            retryable: code.is_retryable(),
            fatal: code.is_fatal(),
            remediation: code.default_remediation().to_string(),
            context: None,
        }
    }

    pub fn with_context(mut self, ctx: Value) -> Self {
        self.context = Some(ctx);
        self
    }

    pub fn with_remediation(mut self, remediation: impl Into<String>) -> Self {
        self.remediation = remediation.into();
        self
    }

    pub fn code_string(&self) -> &'static str {
        self.code.code_string()
    }

    pub fn is_retryable(&self) -> bool {
        self.code.is_retryable()
    }

    pub fn is_fatal(&self) -> bool {
        self.code.is_fatal()
    }

    pub fn remediation(&self) -> &str {
        &self.remediation
    }
}

impl fmt::Display for SafetyError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{}:{}] {}", self.code_str, self.reason_code, self.message)
    }
}

impl std::error::Error for SafetyError {}

pub type SafetyResult<T> = Result<T, SafetyError>;
