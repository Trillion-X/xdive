//! Pattern 1: Structured Error Taxonomy for `model-router`.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RouterErrorCode {
    // 1xxx: Config & Open-DATA Loading
    ConfigIoError,
    ConfigParseError,
    ConfigValidationError,

    // 2xxx: Action Execution Ladder
    LadderConfigInvalid,
    LadderRegexInvalid,
    AllRungsFailed,

    // 3xxx: Model Catalog & Circuit Breaker
    UnknownCatalogVendor,
    CatalogParseError,
    CatalogSizeExceeded,
    CatalogCacheCorrupt,
    CircuitBreakerOpen,

    // 4xxx: Benchmark Registry & Video Model Licence Gate
    InvalidMetrics,
    InvalidStatus,
    MissingPublicWeights,
    OverLatencyBudget,
    BelowCadenceFloor,
    DuplicateCandidate,
    UnknownCandidate,
    WeightDownloadBlocked,
    WeightsDownloadedViolation,
    UnknownModelId,
    MissingEntryField,
    JurisdictionExcluded,
    RevenueThresholdExceeded,
    UnverifiedLicence,
    HardwareUnsupported,

    // 5xxx: Instant Fast-Path & Link Validation
    NoScreenFrame,
    PointerRequired,
    OpenSchemeRefused,
    OpenInvalidUrl,
    InstantCommandError,

    // 6xxx: Pluggable Transport Adapter Registry
    AdapterNotFound,
    AdapterAlreadyRegistered,
    AdapterInvocationFailed,
    LoopbackRequired,

    // 7xxx: Persistence & Digest Integrity
    StoreIoError,
    DigestMismatch,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RouterError {
    pub code: RouterErrorCode,
    pub policy_code: String,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub remediation: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context: Option<Value>,
}

impl RouterError {
    pub fn new(
        code: RouterErrorCode,
        policy_code: impl Into<String>,
        message: impl Into<String>,
    ) -> Self {
        Self {
            code,
            policy_code: policy_code.into(),
            message: message.into(),
            remediation: Some(default_remediation(code).to_string()),
            context: None,
        }
    }

    pub fn with_context(mut self, context: Value) -> Self {
        self.context = Some(context);
        self
    }

    pub fn code_string(&self) -> &'static str {
        match self.code {
            RouterErrorCode::ConfigIoError => "E1001",
            RouterErrorCode::ConfigParseError => "E1002",
            RouterErrorCode::ConfigValidationError => "E1003",
            RouterErrorCode::LadderConfigInvalid => "E2001",
            RouterErrorCode::LadderRegexInvalid => "E2002",
            RouterErrorCode::AllRungsFailed => "E2003",
            RouterErrorCode::UnknownCatalogVendor => "E3001",
            RouterErrorCode::CatalogParseError => "E3002",
            RouterErrorCode::CatalogSizeExceeded => "E3003",
            RouterErrorCode::CatalogCacheCorrupt => "E3004",
            RouterErrorCode::CircuitBreakerOpen => "E3005",
            RouterErrorCode::InvalidMetrics => "E4001",
            RouterErrorCode::InvalidStatus => "E4002",
            RouterErrorCode::MissingPublicWeights => "E4003",
            RouterErrorCode::OverLatencyBudget => "E4004",
            RouterErrorCode::BelowCadenceFloor => "E4005",
            RouterErrorCode::DuplicateCandidate => "E4006",
            RouterErrorCode::UnknownCandidate => "E4007",
            RouterErrorCode::WeightDownloadBlocked => "E4008",
            RouterErrorCode::WeightsDownloadedViolation => "E4009",
            RouterErrorCode::UnknownModelId => "E4010",
            RouterErrorCode::MissingEntryField => "E4011",
            RouterErrorCode::JurisdictionExcluded => "E4012",
            RouterErrorCode::RevenueThresholdExceeded => "E4013",
            RouterErrorCode::UnverifiedLicence => "E4014",
            RouterErrorCode::HardwareUnsupported => "E4015",
            RouterErrorCode::NoScreenFrame => "E5001",
            RouterErrorCode::PointerRequired => "E5002",
            RouterErrorCode::OpenSchemeRefused => "E5003",
            RouterErrorCode::OpenInvalidUrl => "E5004",
            RouterErrorCode::InstantCommandError => "E5005",
            RouterErrorCode::AdapterNotFound => "E6001",
            RouterErrorCode::AdapterAlreadyRegistered => "E6002",
            RouterErrorCode::AdapterInvocationFailed => "E6003",
            RouterErrorCode::LoopbackRequired => "E6004",
            RouterErrorCode::StoreIoError => "E7001",
            RouterErrorCode::DigestMismatch => "E7002",
        }
    }

    pub fn is_retryable(&self) -> bool {
        matches!(
            self.code,
            RouterErrorCode::ConfigIoError
                | RouterErrorCode::CircuitBreakerOpen
                | RouterErrorCode::AdapterInvocationFailed
                | RouterErrorCode::StoreIoError
        )
    }

    pub fn is_fatal(&self) -> bool {
        matches!(
            self.code,
            RouterErrorCode::WeightDownloadBlocked
                | RouterErrorCode::WeightsDownloadedViolation
                | RouterErrorCode::JurisdictionExcluded
                | RouterErrorCode::RevenueThresholdExceeded
                | RouterErrorCode::UnverifiedLicence
                | RouterErrorCode::OpenSchemeRefused
                | RouterErrorCode::LoopbackRequired
                | RouterErrorCode::DigestMismatch
        )
    }

    pub fn remediation(&self) -> Option<&str> {
        self.remediation.as_deref()
    }
}

fn default_remediation(code: RouterErrorCode) -> &'static str {
    match code {
        RouterErrorCode::ConfigIoError => "Check DATA file path and read permissions.",
        RouterErrorCode::ConfigParseError => "Fix JSON syntax in DATA file.",
        RouterErrorCode::ConfigValidationError => "Correct out-of-range or missing DATA policy fields.",
        RouterErrorCode::LadderConfigInvalid => "Provide a valid action-execution-ladder.json object.",
        RouterErrorCode::LadderRegexInvalid => "Fix invalid regex pattern in domain ladder DATA.",
        RouterErrorCode::AllRungsFailed => "Inspect attempt errors and verify at least one rung handler is healthy.",
        RouterErrorCode::UnknownCatalogVendor => "Register a vendor with catalog=true in read-data/vendors.json and a parser.",
        RouterErrorCode::CatalogParseError => "Ensure remote catalog JSON includes a 'data' model array.",
        RouterErrorCode::CatalogSizeExceeded => "Refuse oversized catalog payload beyond MAX_BYTES safety cap.",
        RouterErrorCode::CatalogCacheCorrupt => "Refresh catalog from network or remove corrupt cache file.",
        RouterErrorCode::CircuitBreakerOpen => "Wait for cooldown window or serve stale cache / fallback provider.",
        RouterErrorCode::InvalidMetrics => "Ensure latency_ms and action_hz are finite and strictly positive.",
        RouterErrorCode::InvalidStatus => "Use a status listed in allowed_statuses in one-pass-act-candidates.json.",
        RouterErrorCode::MissingPublicWeights => "Do not promote reference-only candidates without public weights.",
        RouterErrorCode::OverLatencyBudget => "Optimize candidate latency below max_local_latency_ms before promoting.",
        RouterErrorCode::BelowCadenceFloor => "Ensure candidate cadence meets or exceeds min_action_hz.",
        RouterErrorCode::DuplicateCandidate => "Use a unique candidate_id when appending to the benchmark registry.",
        RouterErrorCode::UnknownCandidate => "Register the candidate before checking promotion.",
        RouterErrorCode::WeightDownloadBlocked => "Automatic video weight downloads are forbidden by policy.",
        RouterErrorCode::WeightsDownloadedViolation => "Catalogue cannot mark weights_downloaded=true when downloads are blocked.",
        RouterErrorCode::UnknownModelId => "Add the model record to read-data/video-model-catalogue.json.",
        RouterErrorCode::MissingEntryField => "Populate all required_entry_fields for every video model record.",
        RouterErrorCode::JurisdictionExcluded => "Choose a model whose weights licence permits this deployment jurisdiction.",
        RouterErrorCode::RevenueThresholdExceeded => "Obtain a commercial licence or pick a permissive-weight model.",
        RouterErrorCode::UnverifiedLicence => "Only ship commercial-clear permissive models (never NOASSERTION, CC-BY-NC, or GPL/AGPL).",
        RouterErrorCode::HardwareUnsupported => "Target a backend declared in supported_backends for this model.",
        RouterErrorCode::NoScreenFrame => "Provide positive screen frame width and height.",
        RouterErrorCode::PointerRequired => "Move pointer over the visible screen before issuing a click.",
        RouterErrorCode::OpenSchemeRefused => "Use only http:, https:, or mailto: links.",
        RouterErrorCode::OpenInvalidUrl => "Fix malformed URL or percent-encode spaces as %20.",
        RouterErrorCode::InstantCommandError => "Route this request to the full model planner.",
        RouterErrorCode::AdapterNotFound => "Register the requested transport adapter in TransportAdapterRegistry.",
        RouterErrorCode::AdapterAlreadyRegistered => "Use replace() or a distinct transport_id when registering adapters.",
        RouterErrorCode::AdapterInvocationFailed => "Check provider health, credentials, and circuit breaker state.",
        RouterErrorCode::LoopbackRequired => "Local voice/STT endpoints may only connect to loopback hosts.",
        RouterErrorCode::StoreIoError => "Check store path permissions and disk availability.",
        RouterErrorCode::DigestMismatch => "Refuse tampered store and restore from verified backup.",
    }
}

impl fmt::Display for RouterError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{}:{}] {}", self.code_string(), self.policy_code, self.message)
    }
}

impl std::error::Error for RouterError {}

pub type Result<T> = std::result::Result<T, RouterError>;

/// Produce deterministic sorted-key compact JSON bytes for SHA-256 digests.
pub fn canonical_json_bytes(value: &Value) -> Vec<u8> {
    let mut out = String::new();
    write_canonical(value, &mut out);
    out.into_bytes()
}

fn write_canonical(value: &Value, out: &mut String) {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        Value::Number(n) => out.push_str(&n.to_string()),
        Value::String(s) => {
            out.push_str(&serde_json::to_string(s).unwrap_or_else(|_| "\"\"".to_string()));
        }
        Value::Array(arr) => {
            out.push('[');
            for (i, item) in arr.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_canonical(item, out);
            }
            out.push(']');
        }
        Value::Object(map) => {
            out.push('{');
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            for (i, k) in keys.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                out.push_str(&serde_json::to_string(k).unwrap_or_else(|_| "\"\"".to_string()));
                out.push(':');
                if let Some(v) = map.get(*k) {
                    write_canonical(v, out);
                }
            }
            out.push('}');
        }
    }
}
