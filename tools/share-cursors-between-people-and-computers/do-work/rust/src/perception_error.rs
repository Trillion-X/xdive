//! Pattern 1: Structured Error Taxonomy + Pattern 12 Data Integrity Guards +
//! Pure-Rust FIPS 180-4 SHA-256, HMAC-SHA256, constant-time compare, base64url, and canonical JSON.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::BTreeMap;
use std::fmt;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum PerceptionError {
    InvalidConfig { field: String, detail: String },
    InvalidInput { field: String, detail: String },
    GlobalInputRefused { detail: String },
    GazeResolutionFailed { code: String, detail: String },
    WireError { detail: String },
    PointerError { detail: String },
    TransportAddressError { detail: String },
    EnvelopeVerificationFailed { code: String, detail: String },
    HeavyComputeLeakBlocked { detail: String },
    LocalOnlyPrivacyViolation { detail: String },
    CursorCommentError { code: String, detail: String },
    CursorSurfaceError { code: String, detail: String },
    ReplayError { detail: String },
    IoError { path: String, detail: String },
    SerializationError { detail: String },
}

impl PerceptionError {
    pub fn code_string(&self) -> &str {
        match self {
            Self::InvalidConfig { .. } => "PERCEPTION_INVALID_CONFIG",
            Self::InvalidInput { .. } => "PERCEPTION_INVALID_INPUT",
            Self::GlobalInputRefused { .. } => "GLOBAL_INPUT_REFUSED",
            Self::GazeResolutionFailed { code, .. } => code.as_str(),
            Self::WireError { .. } => "DEXTER_WIRE_ERROR",
            Self::PointerError { .. } => "DEXTER_POINTER_ERROR",
            Self::TransportAddressError { .. } => "INVALID_P2P_ADDRESS",
            Self::EnvelopeVerificationFailed { code, .. } => code.as_str(),
            Self::HeavyComputeLeakBlocked { .. } => "HEAVY_COMPUTE_LEAK_BLOCKED",
            Self::LocalOnlyPrivacyViolation { .. } => "LOCAL_ONLY_PRIVACY_VIOLATION",
            Self::CursorCommentError { code, .. } => code.as_str(),
            Self::CursorSurfaceError { code, .. } => code.as_str(),
            Self::ReplayError { .. } => "SESSION_REPLAY_ERROR",
            Self::IoError { .. } => "PERCEPTION_IO_ERROR",
            Self::SerializationError { .. } => "PERCEPTION_SERIALIZATION_ERROR",
        }
    }

    pub fn is_retryable(&self) -> bool {
        matches!(
            self,
            Self::IoError { .. } | Self::GazeResolutionFailed { .. }
        )
    }

    pub fn is_fatal(&self) -> bool {
        matches!(
            self,
            Self::InvalidConfig { .. }
                | Self::GlobalInputRefused { .. }
                | Self::HeavyComputeLeakBlocked { .. }
                | Self::LocalOnlyPrivacyViolation { .. }
        )
    }

    pub fn remediation(&self) -> &'static str {
        match self {
            Self::InvalidConfig { .. } => "Validate read-data/*.json schemas and numeric ranges.",
            Self::InvalidInput { .. } => "Ensure all coordinates, timestamps, and weights are finite.",
            Self::GlobalInputRefused { .. } => "Route control output to an app-targeted PID or fixture sink, never global OS HID.",
            Self::GazeResolutionFailed { .. } => "Hold steady fixation over a single target inside the deictic fusion window.",
            Self::WireError { .. } => "Verify dexter-server speaks protocol 106 with strict msgpack types.",
            Self::PointerError { .. } => "Provide a valid ws:// or wss://host/ws URL without embedded credentials.",
            Self::TransportAddressError { .. } => "Use only Tailscale (100.64.0.0/10, fd7a:115c:a1e0::/48, *.ts.net), RFC1918 LAN, *.local, or loopback addresses.",
            Self::EnvelopeVerificationFailed { .. } => "Re-sign envelope/token with the room secret and check system clock skew.",
            Self::HeavyComputeLeakBlocked { .. } => "Keep STT/TTS/vision/LLM workloads and raw media on local_device; send only small structured deltas.",
            Self::LocalOnlyPrivacyViolation { .. } => "Switch mode out of local_only before attaching remote mesh peers.",
            Self::CursorCommentError { .. } => "Verify token/Host/Origin, actor_kind, surface_kind, anchor_kind, and non-empty body.",
            Self::CursorSurfaceError { .. } => "Use declared surface_kind, actor_kind, coord_mode, and in-bounds coordinates.",
            Self::ReplayError { .. } => "Provide a valid session_id and existing events or snapshot.",
            Self::IoError { .. } => "Verify directory permissions and free disk space.",
            Self::SerializationError { .. } => "Supply valid UTF-8 JSON matching the documented schema.",
        }
    }
}

impl fmt::Display for PerceptionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{}] {:?}", self.code_string(), self)
    }
}

impl std::error::Error for PerceptionError {}

pub fn check_finite(v: f64, field: &str) -> Result<f64, PerceptionError> {
    if !v.is_finite() {
        return Err(PerceptionError::InvalidInput {
            field: field.into(),
            detail: format!("non-finite float: {v}"),
        });
    }
    Ok(v)
}

pub fn clamp(v: f64, lo: f64, hi: f64) -> f64 {
    if v < lo {
        lo
    } else if v > hi {
        hi
    } else {
        v
    }
}

/// Constant-time byte comparison to prevent timing side-channels on HMAC/tokens.
pub fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

// ---------------------------------------------------------------------------
// Pure-Rust FIPS 180-4 SHA-256 & RFC 2104 HMAC-SHA256 (zero external crypto crates)
// ---------------------------------------------------------------------------

const SHA256_K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

pub fn sha256_bytes(data: &[u8]) -> [u8; 32] {
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ];
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut msg = Vec::with_capacity(data.len() + 72);
    msg.extend_from_slice(data);
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    let mut w = [0u32; 64];
    for chunk in msg.chunks_exact(64) {
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[4 * i],
                chunk[4 * i + 1],
                chunk[4 * i + 2],
                chunk[4 * i + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(SHA256_K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    let mut out = [0u8; 32];
    for (i, word) in h.iter().enumerate() {
        out[4 * i..4 * i + 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

pub fn hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut s = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        s.push(HEX[(b >> 4) as usize] as char);
        s.push(HEX[(b & 0x0f) as usize] as char);
    }
    s
}

pub fn sha256_hex(data: &[u8]) -> String {
    hex_lower(&sha256_bytes(data))
}

pub fn hmac_sha256_hex(secret: &str, message: &[u8]) -> Result<String, PerceptionError> {
    if secret.is_empty() {
        return Err(PerceptionError::EnvelopeVerificationFailed {
            code: "MISSING_SECRET".into(),
            detail: "HMAC secret must be a non-empty string".into(),
        });
    }
    let key_bytes = secret.as_bytes();
    let mut k_block = [0u8; 64];
    if key_bytes.len() > 64 {
        let hashed = sha256_bytes(key_bytes);
        k_block[..32].copy_from_slice(&hashed);
    } else {
        k_block[..key_bytes.len()].copy_from_slice(key_bytes);
    }
    let mut ipad = [0x36u8; 64];
    let mut opad = [0x5cu8; 64];
    for i in 0..64 {
        ipad[i] ^= k_block[i];
        opad[i] ^= k_block[i];
    }
    let mut inner = Vec::with_capacity(64 + message.len());
    inner.extend_from_slice(&ipad);
    inner.extend_from_slice(message);
    let inner_hash = sha256_bytes(&inner);

    let mut outer = Vec::with_capacity(64 + 32);
    outer.extend_from_slice(&opad);
    outer.extend_from_slice(&inner_hash);
    Ok(hex_lower(&sha256_bytes(&outer)))
}

// ---------------------------------------------------------------------------
// Base64url (RFC 4648 §5, no padding)
// ---------------------------------------------------------------------------

const B64URL: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

pub fn b64url_encode(input: &[u8]) -> String {
    let mut out = String::with_capacity((input.len() * 4 + 2) / 3);
    let mut i = 0;
    while i < input.len() {
        let b0 = input[i] as u32;
        let b1 = if i + 1 < input.len() { input[i + 1] as u32 } else { 0 };
        let b2 = if i + 2 < input.len() { input[i + 2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(B64URL[((triple >> 18) & 0x3f) as usize] as char);
        out.push(B64URL[((triple >> 12) & 0x3f) as usize] as char);
        if i + 1 < input.len() {
            out.push(B64URL[((triple >> 6) & 0x3f) as usize] as char);
        }
        if i + 2 < input.len() {
            out.push(B64URL[(triple & 0x3f) as usize] as char);
        }
        i += 3;
    }
    out
}

pub fn b64url_decode(token: &str) -> Result<Vec<u8>, PerceptionError> {
    let mut vals = Vec::with_capacity(token.len());
    for b in token.bytes() {
        if b == b'=' {
            continue;
        }
        let v = match b {
            b'A'..=b'Z' => b - b'A',
            b'a'..=b'z' => b - b'a' + 26,
            b'0'..=b'9' => b - b'0' + 52,
            b'-' => 62,
            b'_' => 63,
            _ => {
                return Err(PerceptionError::EnvelopeVerificationFailed {
                    code: "MALFORMED_TOKEN".into(),
                    detail: "invalid base64url byte".into(),
                });
            }
        };
        vals.push(v);
    }
    let mut out = Vec::with_capacity((vals.len() * 3) / 4);
    let mut i = 0;
    while i < vals.len() {
        if i + 1 >= vals.len() {
            return Err(PerceptionError::EnvelopeVerificationFailed {
                code: "MALFORMED_TOKEN".into(),
                detail: "truncated base64url payload".into(),
            });
        }
        let v0 = vals[i] as u32;
        let v1 = vals[i + 1] as u32;
        let v2 = if i + 2 < vals.len() { vals[i + 2] as u32 } else { 0 };
        let v3 = if i + 3 < vals.len() { vals[i + 3] as u32 } else { 0 };
        out.push(((v0 << 2) | (v1 >> 4)) as u8);
        if i + 2 < vals.len() {
            out.push((((v1 & 0x0f) << 4) | (v2 >> 2)) as u8);
        }
        if i + 3 < vals.len() {
            out.push((((v2 & 0x03) << 6) | v3) as u8);
        }
        i += 4;
    }
    Ok(out)
}

/// Recursively sort all JSON object keys and emit compact JSON matching Python
/// `json.dumps(v, sort_keys=True, separators=(",", ":"), ensure_ascii=False)`.
pub fn canonicalize_json(v: &Value) -> String {
    fn sort_val(v: &Value) -> Value {
        match v {
            Value::Object(map) => {
                let mut sorted: BTreeMap<String, Value> = BTreeMap::new();
                for (k, val) in map {
                    sorted.insert(k.clone(), sort_val(val));
                }
                let mut out = Map::new();
                for (k, val) in sorted {
                    out.insert(k, val);
                }
                Value::Object(out)
            }
            Value::Array(arr) => Value::Array(arr.iter().map(sort_val).collect()),
            other => other.clone(),
        }
    }
    serde_json::to_string(&sort_val(v)).unwrap_or_default()
}
