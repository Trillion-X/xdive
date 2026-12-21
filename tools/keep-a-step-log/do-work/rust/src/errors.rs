//! Pattern 1: Structured Error Taxonomy for `step-log-engine`.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum StepLogErrorCode {
    // 1xxx: Initialization & configuration
    ConfigInvalid,
    ConfigLoadFailed,
    InvalidInput,

    // 2xxx: Audit ledger, hash chain & epoch compaction
    LocalOnlyForbidden,
    AuditMissingRequiredField,
    AuditInvalidActorKind,
    AuditInvalidDecision,
    AuditChainMismatch,

    // 3xxx: Claim evidence verification
    UngroundedClaim,

    // 4xxx: Disk growth budget guard
    DiskUnknownScope,
    DiskBudgetExceeded,
    DiskRunawayGrowth,
    DiskVolumeFreeCritical,
    DiskRetiredLegacyHome,
    DiskInvalidObservation,

    // 5xxx: Held-out evaluation harness
    EvalInvalidSplit,
    EvalDuplicateCaseId,
    EvalContentHashOverlap,
    EvalHeldOutLeakageBlocked,
    EvalNonHeldOutInFinalEval,
    EvalInsufficientHeldOutCases,
    EvalUnknownCase,

    // 6xxx: History timeline, owner parity, progress tab & step check views
    HistoryWidgetForbidden,
    HistoryViewBindingMissing,
    HistoryViewBindingWrongTab,
    HistoryInvalidEntry,
    HistoryInvalidPageSize,
    ParityUnknownFeature,
    ParityInvalidCoverageState,
    ParityCoveredRequiresOwner,
    ParityGapRequiresTaskId,
    ProgressForbiddenTabMount,
    ProgressWrongTabTarget,
    ProgressInvalidStep,
    StepCheckInvalidStatus,

    // 7xxx: IO & persistence
    IoError,
    SerializationError,
}

impl StepLogErrorCode {
    pub fn code_string(self) -> &'static str {
        match self {
            Self::ConfigInvalid => "S1001",
            Self::ConfigLoadFailed => "S1002",
            Self::InvalidInput => "S1003",

            Self::LocalOnlyForbidden => "S2001",
            Self::AuditMissingRequiredField => "S2002",
            Self::AuditInvalidActorKind => "S2003",
            Self::AuditInvalidDecision => "S2004",
            Self::AuditChainMismatch => "S2005",

            Self::UngroundedClaim => "S3001",

            Self::DiskUnknownScope => "S4001",
            Self::DiskBudgetExceeded => "S4002",
            Self::DiskRunawayGrowth => "S4003",
            Self::DiskVolumeFreeCritical => "S4004",
            Self::DiskRetiredLegacyHome => "S4005",
            Self::DiskInvalidObservation => "S4006",

            Self::EvalInvalidSplit => "S5001",
            Self::EvalDuplicateCaseId => "S5002",
            Self::EvalContentHashOverlap => "S5003",
            Self::EvalHeldOutLeakageBlocked => "S5004",
            Self::EvalNonHeldOutInFinalEval => "S5005",
            Self::EvalInsufficientHeldOutCases => "S5006",
            Self::EvalUnknownCase => "S5007",

            Self::HistoryWidgetForbidden => "S6001",
            Self::HistoryViewBindingMissing => "S6002",
            Self::HistoryViewBindingWrongTab => "S6003",
            Self::HistoryInvalidEntry => "S6004",
            Self::HistoryInvalidPageSize => "S6005",
            Self::ParityUnknownFeature => "S6006",
            Self::ParityInvalidCoverageState => "S6007",
            Self::ParityCoveredRequiresOwner => "S6008",
            Self::ParityGapRequiresTaskId => "S6009",
            Self::ProgressForbiddenTabMount => "S6010",
            Self::ProgressWrongTabTarget => "S6011",
            Self::ProgressInvalidStep => "S6012",
            Self::StepCheckInvalidStatus => "S6013",

            Self::IoError => "S7001",
            Self::SerializationError => "S7002",
        }
    }

    pub fn is_retryable(self) -> bool {
        matches!(self, Self::IoError)
    }

    pub fn is_fatal(self) -> bool {
        matches!(
            self,
            Self::ConfigInvalid
                | Self::ConfigLoadFailed
                | Self::AuditChainMismatch
                | Self::LocalOnlyForbidden
                | Self::EvalHeldOutLeakageBlocked
                | Self::EvalContentHashOverlap
                | Self::DiskRetiredLegacyHome
        )
    }

    pub fn default_remediation(self) -> &'static str {
        match self {
            Self::ConfigInvalid => "Fix invalid fields in read-data/*.json and re-validate.",
            Self::ConfigLoadFailed => "Ensure the read-data/*.json file exists and is valid JSON.",
            Self::InvalidInput => "Supply valid finite parameters matching the schema.",
            Self::LocalOnlyForbidden => "Configure a canonical relational database table sink; remove local-only journal paths.",
            Self::AuditMissingRequiredField => "Populate action_id, actor_id, action_kind, and target_resource.",
            Self::AuditInvalidActorKind => "Use an actor_kind listed in action-audit-table-policy.json.",
            Self::AuditInvalidDecision => "Use a decision listed in action-audit-table-policy.json.",
            Self::AuditChainMismatch => "Halt writes and inspect the tampered audit row index and hashes immediately.",
            Self::UngroundedClaim => "Replace vague nouns with exact tool/file names and cite file:line, row ID, and timestamp.",
            Self::DiskUnknownScope => "Declare the storage scope in disk-growth-budget-policy.json.",
            Self::DiskBudgetExceeded => "Run the scope remediation plan to prune artifacts before retrying writes.",
            Self::DiskRunawayGrowth => "Investigate and stop the runaway writer before resuming writes.",
            Self::DiskVolumeFreeCritical => "Free host volume space above min_volume_free_gib.",
            Self::DiskRetiredLegacyHome => "Migrate state out of the retired legacy home directory.",
            Self::DiskInvalidObservation => "Provide finite non-negative byte counts and elapsed_hours > 0.",
            Self::EvalInvalidSplit => "Use a split listed in held-out-eval-harness-policy.json (tune | held_out).",
            Self::EvalDuplicateCaseId => "Assign a unique case_id.",
            Self::EvalContentHashOverlap => "Remove duplicate content across tune and held_out splits to prevent leakage.",
            Self::EvalHeldOutLeakageBlocked => "Restrict tuning steps strictly to tune case IDs.",
            Self::EvalNonHeldOutInFinalEval => "Run final evaluation exclusively on held_out case IDs.",
            Self::EvalInsufficientHeldOutCases => "Supply at least min_held_out_cases untouched held_out fixtures.",
            Self::EvalUnknownCase => "Register the case ID in the eval harness before referencing it.",
            Self::HistoryWidgetForbidden => "Move forbidden widgets (e.g. progress checklist) to their dedicated tab.",
            Self::HistoryViewBindingMissing => "Register the history_timeline view binding.",
            Self::HistoryViewBindingWrongTab => "Bind history_timeline strictly to the history tab.",
            Self::HistoryInvalidEntry => "Provide valid unique entry_id, actor, kind, ISO timestamp, and summary.",
            Self::HistoryInvalidPageSize => "Keep offset >= 0 and 1 <= limit <= max_page_size.",
            Self::ParityUnknownFeature => "Check feature_id or upsert it first.",
            Self::ParityInvalidCoverageState => "Use a coverage_state listed in competitor-owner-parity-matrix.json.",
            Self::ParityCoveredRequiresOwner => "Register the owner_tool_id before marking a feature covered or partial.",
            Self::ParityGapRequiresTaskId => "Provide a non-empty gap_task_id for gap_unowned rows.",
            Self::ProgressForbiddenTabMount => "Mount progress_checklist_circle only in its dedicated progress tab.",
            Self::ProgressWrongTabTarget => "Bind progress_checklist_circle to dedicated_tab_id.",
            Self::ProgressInvalidStep => "Provide unique step_id, non-empty title, and policy-registered status/actor_kind.",
            Self::StepCheckInvalidStatus => "Use a check_status declared in step-check-view.json.",
            Self::IoError => "Verify directory permissions, disk availability, and file path.",
            Self::SerializationError => "Ensure JSON values contain finite numbers and valid UTF-8.",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StepLogError {
    pub code: StepLogErrorCode,
    pub code_str: String,
    pub reason_code: String,
    pub message: String,
    pub retryable: bool,
    pub fatal: bool,
    pub remediation: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context: Option<Value>,
}

impl StepLogError {
    pub fn new(
        code: StepLogErrorCode,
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

impl fmt::Display for StepLogError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{}:{}] {}", self.code_str, self.reason_code, self.message)
    }
}

impl std::error::Error for StepLogError {}

pub type StepLogResult<T> = Result<T, StepLogError>;
