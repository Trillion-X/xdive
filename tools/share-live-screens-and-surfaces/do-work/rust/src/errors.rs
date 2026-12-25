//! Pattern 1: Structured Error Taxonomy for `share-live-screens-and-surfaces`.

use serde::{Deserialize, Serialize};
use std::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SurfaceBridgeErrorCode {
    // 1xxx: Configuration & Ingress Guards (Pattern 5 & Pattern 12)
    InvalidConfig,
    NonFiniteValue,
    NonPositiveValue,
    InvalidBounds,
    MissingField,

    // 2xxx: Fail-Closed ACL & Host Control Approval
    AclUnknown,
    AclCursorRefused,
    AclDrawRefused,
    AclEraseRefused,
    AclControlRefused,
    AclControlApprovalRequired,
    AclUnknownOperation,

    // 3xxx: Surface & Overlay Primitive Resolution
    UnknownSurface,
    UnsupportedOverlayPrimitive,
    InvalidStrokePoints,

    // 4xxx: Bridge Framing State Machine & Transport
    RoomRevoked,
    FrameBufferOverflow,
    SocketIoError,
    SerializationError,

    // 5xxx: Global Live-Share Invite Links & Reachability (Gates H1, H4)
    LoopbackRefusedForRemote,
    RemoteRelayNotConfigured,
    PublicHttpTlsRequired,
    TokenQueryForbidden,
    InvalidInviteUrl,

    // 6xxx: Room items (sealed overlay items, the roster, the shared area)
    RoomEncryptionRequired,
    RoomDecryptFailed,
    RoomItemRefused,
    RoomActorMismatch,
    RoomPeerUnknown,
    RoomOutsideSharedArea,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SurfaceBridgeError {
    pub code: SurfaceBridgeErrorCode,
    pub acl_code: String,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context: Option<serde_json::Value>,
}

impl SurfaceBridgeError {
    pub fn new(
        code: SurfaceBridgeErrorCode,
        acl_code: impl Into<String>,
        message: impl Into<String>,
    ) -> Self {
        Self {
            code,
            acl_code: acl_code.into(),
            message: message.into(),
            context: None,
        }
    }

    pub fn with_context(mut self, ctx: serde_json::Value) -> Self {
        self.context = Some(ctx);
        self
    }

    /// Stable machine-readable error code (SSOT).
    pub fn code_string(&self) -> &'static str {
        match self.code {
            SurfaceBridgeErrorCode::InvalidConfig => "E1001",
            SurfaceBridgeErrorCode::NonFiniteValue => "E1002",
            SurfaceBridgeErrorCode::NonPositiveValue => "E1003",
            SurfaceBridgeErrorCode::InvalidBounds => "E1004",
            SurfaceBridgeErrorCode::MissingField => "E1005",

            SurfaceBridgeErrorCode::AclUnknown => "E2001",
            SurfaceBridgeErrorCode::AclCursorRefused => "E2002",
            SurfaceBridgeErrorCode::AclDrawRefused => "E2003",
            SurfaceBridgeErrorCode::AclEraseRefused => "E2004",
            SurfaceBridgeErrorCode::AclControlRefused => "E2005",
            SurfaceBridgeErrorCode::AclControlApprovalRequired => "E2006",
            SurfaceBridgeErrorCode::AclUnknownOperation => "E2007",

            SurfaceBridgeErrorCode::UnknownSurface => "E3001",
            SurfaceBridgeErrorCode::UnsupportedOverlayPrimitive => "E3002",
            SurfaceBridgeErrorCode::InvalidStrokePoints => "E3003",

            SurfaceBridgeErrorCode::RoomRevoked => "E4001",
            SurfaceBridgeErrorCode::FrameBufferOverflow => "E4002",
            SurfaceBridgeErrorCode::SocketIoError => "E4003",
            SurfaceBridgeErrorCode::SerializationError => "E4004",

            SurfaceBridgeErrorCode::LoopbackRefusedForRemote => "E5001",
            SurfaceBridgeErrorCode::RemoteRelayNotConfigured => "E5002",
            SurfaceBridgeErrorCode::PublicHttpTlsRequired => "E5003",
            SurfaceBridgeErrorCode::TokenQueryForbidden => "E5004",
            SurfaceBridgeErrorCode::InvalidInviteUrl => "E5005",

            SurfaceBridgeErrorCode::RoomEncryptionRequired => "E6001",
            SurfaceBridgeErrorCode::RoomDecryptFailed => "E6002",
            SurfaceBridgeErrorCode::RoomItemRefused => "E6003",
            SurfaceBridgeErrorCode::RoomActorMismatch => "E6004",
            SurfaceBridgeErrorCode::RoomPeerUnknown => "E6005",
            SurfaceBridgeErrorCode::RoomOutsideSharedArea => "E6006",
        }
    }

    pub fn is_retryable(&self) -> bool {
        matches!(self.code, SurfaceBridgeErrorCode::SocketIoError)
    }

    pub fn is_fatal(&self) -> bool {
        matches!(
            self.code,
            SurfaceBridgeErrorCode::InvalidConfig | SurfaceBridgeErrorCode::RoomRevoked
        )
    }

    pub fn remediation(&self) -> &'static str {
        match self.code {
            SurfaceBridgeErrorCode::InvalidConfig => "Fix SurfaceBridgeConfig values and re-validate",
            SurfaceBridgeErrorCode::NonFiniteValue => "Supply finite numeric coordinates (no NaN/Infinity)",
            SurfaceBridgeErrorCode::NonPositiveValue => "Supply strictly positive dimensions/scale/radius",
            SurfaceBridgeErrorCode::InvalidBounds => "Provide valid widthPt, heightPt, backingScale, streamW, streamH",
            SurfaceBridgeErrorCode::MissingField => "Include all required fields on the overlay/control event",
            SurfaceBridgeErrorCode::AclUnknown => "Use a configured ACL mode (view, draw, control)",
            SurfaceBridgeErrorCode::AclCursorRefused
            | SurfaceBridgeErrorCode::AclDrawRefused
            | SurfaceBridgeErrorCode::AclEraseRefused => {
                "Grant draw or control ACL to the actor on this surface"
            }
            SurfaceBridgeErrorCode::AclControlRefused => {
                "Grant control ACL on both peer and surface before routing input"
            }
            SurfaceBridgeErrorCode::AclControlApprovalRequired => {
                "Obtain an active, non-revoked, unexpired per-session host control approval"
            }
            SurfaceBridgeErrorCode::AclUnknownOperation => {
                "Use a supported operation (view, switch, cursor, draw, erase, control)"
            }
            SurfaceBridgeErrorCode::UnknownSurface => "Register the surface before translating events for it",
            SurfaceBridgeErrorCode::UnsupportedOverlayPrimitive => {
                "Use a registered overlay primitive kind or register a custom handler"
            }
            SurfaceBridgeErrorCode::InvalidStrokePoints => "Provide at least 2 finite normalized stroke points",
            SurfaceBridgeErrorCode::RoomRevoked => "Room was revoked by host; close session and rejoin if re-invited",
            SurfaceBridgeErrorCode::FrameBufferOverflow => "Split oversized SSE frame or raise max_sse_line_bytes",
            SurfaceBridgeErrorCode::SocketIoError => "Verify xdive control socket is running and retry",
            SurfaceBridgeErrorCode::SerializationError => "Verify JSON wire syntax and field types",
            SurfaceBridgeErrorCode::LoopbackRefusedForRemote => {
                "Configure XDIVE_SHARE_PUBLIC_BASE_URL or an HTTPS relay route; loopback addresses cannot be shared remotely"
            }
            SurfaceBridgeErrorCode::RemoteRelayNotConfigured => {
                "Configure XDIVE_SHARE_PUBLIC_BASE_URL or enable an HTTPS route in read-data/share-transports.json"
            }
            SurfaceBridgeErrorCode::PublicHttpTlsRequired => {
                "Use https:// for remote invite origins so WebCrypto and E2EE remain enabled"
            }
            SurfaceBridgeErrorCode::TokenQueryForbidden => {
                "Move capability tokens and E2EE keys into the URL #fragment (#t=...&k=...) and remove query params"
            }
            SurfaceBridgeErrorCode::InvalidInviteUrl => {
                "Supply a canonical HTTPS invite URL in the form https://<relay>/r/<room_id>#t=<token>&k=<e2ee_key>"
            }
            SurfaceBridgeErrorCode::RoomEncryptionRequired => "Seal the item with the room key before it is sent",
            SurfaceBridgeErrorCode::RoomDecryptFailed => "The room key does not open this item; check the room link",
            SurfaceBridgeErrorCode::RoomItemRefused => "Send a well-formed overlay event under the size limit",
            SurfaceBridgeErrorCode::RoomActorMismatch => "The sealed item must name the same sender and surface as the room",
            SurfaceBridgeErrorCode::RoomPeerUnknown => "Only people the host invited may draw or point in this room",
            SurfaceBridgeErrorCode::RoomOutsideSharedArea => "Only what lies on the shared screen or window is sent",
        }
    }

    pub fn to_json_value(&self) -> serde_json::Value {
        serde_json::json!({
            "error": true,
            "code": self.code_string(),
            "acl_code": self.acl_code,
            "message": self.message,
            "remediation": self.remediation(),
            "retryable": self.is_retryable(),
            "fatal": self.is_fatal(),
            "context": self.context,
        })
    }
}

impl fmt::Display for SurfaceBridgeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{}:{}] {}", self.code_string(), self.acl_code, self.message)
    }
}

impl std::error::Error for SurfaceBridgeError {}

/// Pattern 12: Ingress finite guard.
#[inline]
pub fn assert_finite(value: f64, name: &str) -> Result<f64, SurfaceBridgeError> {
    if !value.is_finite() {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::NonFiniteValue,
            "NON_FINITE_VALUE",
            format!("{name} must be a finite number, got {value}"),
        ));
    }
    Ok(value)
}

/// Pattern 12: Ingress finite positive guard.
#[inline]
pub fn assert_positive(value: f64, name: &str) -> Result<f64, SurfaceBridgeError> {
    if !value.is_finite() || value <= 0.0 {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::NonPositiveValue,
            "NON_POSITIVE_VALUE",
            format!("{name} must be a finite positive number, got {value}"),
        ));
    }
    Ok(value)
}
