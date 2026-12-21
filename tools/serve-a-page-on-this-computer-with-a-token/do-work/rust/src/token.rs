//! Pattern 12: Cryptographic token generation, constant-time token validation,
//! Host allowlist, Origin enforcement, and URL-encoded form parsing.

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use constant_time_eq::constant_time_eq;
use percent_encoding::percent_decode_str;
use rand::RngCore;
use std::collections::BTreeMap;

/// Generate a cryptographically random 24-byte URL-safe base64 token (32 chars, matching `secrets.token_urlsafe(24)`).
pub fn generate_token() -> String {
    let mut bytes = [0u8; 24];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    URL_SAFE_NO_PAD.encode(bytes)
}

/// Constant-time token comparison. Rejects empty expected or provided tokens fail-closed.
pub fn constant_time_token_eq(provided: &str, expected: &str) -> bool {
    if expected.is_empty() || provided.is_empty() {
        return false;
    }
    constant_time_eq(provided.as_bytes(), expected.as_bytes())
}

/// Verify Host header matches loopback `127.0.0.1:{port}` or `localhost:{port}`.
pub fn validate_loopback_host(host_header: Option<&str>, port: u16) -> bool {
    let Some(host) = host_header else {
        return false;
    };
    host == format!("127.0.0.1:{port}") || host == format!("localhost:{port}")
}

/// Verify Origin header (if present) exactly equals `http://{host}` — blocks cross-origin POSTs.
pub fn validate_same_origin(origin_header: Option<&str>, host_header: Option<&str>) -> bool {
    let Some(origin) = origin_header else {
        return true;
    };
    let Some(host) = host_header else {
        return false;
    };
    origin == format!("http://{host}")
}

/// Parse `application/x-www-form-urlencoded` body keeping first value per key (matching `parse_qs(..., keep_blank_values=True)`).
pub fn parse_form_urlencoded(body: &[u8]) -> BTreeMap<String, String> {
    let raw = String::from_utf8_lossy(body);
    let mut out = BTreeMap::new();
    for pair in raw.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (raw_k, raw_v) = match pair.split_once('=') {
            Some((k, v)) => (k, v),
            None => (pair, ""),
        };
        let k = decode_form_component(raw_k);
        let v = decode_form_component(raw_v);
        out.entry(k).or_insert(v);
    }
    out
}

fn decode_form_component(input: &str) -> String {
    let plus_as_space = input.replace('+', " ");
    percent_decode_str(&plus_as_space)
        .decode_utf8_lossy()
        .into_owned()
}
