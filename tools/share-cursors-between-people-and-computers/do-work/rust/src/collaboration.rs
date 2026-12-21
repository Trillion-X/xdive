//! Pure-Rust ports of `sync_transports.py` (474L), `session_replay.py` (682L),
//! `cursor_comment_hub.py` (364L), and `workspace_cursors.py` (255L) in `space-layer-engine`.
//!
//! Zero external crypto/network crates: uses pure-Rust SHA-256, HMAC-SHA256, constant-time
//! comparison, base64url, BLAKE3 (`crate::compute_identity`), and native `crate::eval_layer_algebra`.

use crate::perception_error::{
    b64url_decode, b64url_encode, canonicalize_json, check_finite, ct_eq, hmac_sha256_hex,
    sha256_hex, PerceptionError,
};
use crate::{compute_identity, eval_layer_algebra, LayerAlgebraRequest, LayerNode};
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::net::{Ipv4Addr, Ipv6Addr};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

pub const SYNC_PROTOCOL_VERSION: u64 = 1;
pub const CAPABILITY_TOKEN_PREFIX: &str = "xdcap1";

fn now_ms_u64() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

fn expand_tilde(path: impl AsRef<Path>) -> PathBuf {
    let raw = path.as_ref().to_string_lossy();
    if raw == "~" {
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home);
        }
    } else if let Some(rest) = raw.strip_prefix("~/") {
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home).join(rest);
        }
    }
    path.as_ref().to_path_buf()
}

/// Python-compatible `json.dumps(obj, sort_keys=True)` serializer (separators `", "` / `": "`).
pub fn canonicalize_json_python_default(val: &Value) -> String {
    match val {
        Value::Null => "null".to_string(),
        Value::Bool(b) => if *b { "true" } else { "false" }.to_string(),
        Value::Number(n) => n.to_string(),
        Value::String(s) => serde_json::to_string(s).unwrap_or_else(|_| "\"\"".to_string()),
        Value::Array(arr) => {
            let parts: Vec<String> = arr.iter().map(canonicalize_json_python_default).collect();
            format!("[{}]", parts.join(", "))
        }
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            let parts: Vec<String> = keys
                .into_iter()
                .map(|k| {
                    let ks = serde_json::to_string(k).unwrap_or_else(|_| "\"\"".to_string());
                    let vs = canonicalize_json_python_default(&map[k]);
                    format!("{ks}: {vs}")
                })
                .collect();
            format!("{{{}}}", parts.join(", "))
        }
    }
}

/// Accept either a JSON array of strings OR a JSON object whose keys are the set members
/// (matching the real `read-data/sync-policies.json` where `heavy_compute_workloads` and
/// `transport_modes` are objects).
fn deserialize_keys_or_vec<'de, D>(deserializer: D) -> Result<HashSet<String>, D::Error>
where
    D: Deserializer<'de>,
{
    let val = Value::deserialize(deserializer)?;
    match val {
        Value::Array(arr) => Ok(arr
            .into_iter()
            .filter_map(|v| v.as_str().map(|s| s.to_ascii_lowercase()))
            .collect()),
        Value::Object(map) => Ok(map.keys().map(|k| k.to_ascii_lowercase()).collect()),
        _ => Err(serde::de::Error::custom(
            "expected array of strings or object map",
        )),
    }
}

fn deserialize_lowercase_set<'de, D>(deserializer: D) -> Result<HashSet<String>, D::Error>
where
    D: Deserializer<'de>,
{
    let raw: HashSet<String> = HashSet::deserialize(deserializer)?;
    Ok(raw
        .into_iter()
        .map(|s| s.trim().to_ascii_lowercase())
        .collect())
}

// ===========================================================================
// 1. sync_transports.py parity
// ===========================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SyncPolicyConfig {
    #[serde(deserialize_with = "deserialize_lowercase_set")]
    pub allowed_delta_operations: HashSet<String>,
    #[serde(deserialize_with = "deserialize_lowercase_set")]
    pub forbidden_operations: HashSet<String>,
    #[serde(deserialize_with = "deserialize_keys_or_vec")]
    pub heavy_compute_workloads: HashSet<String>,
    #[serde(deserialize_with = "deserialize_lowercase_set")]
    pub forbidden_payload_keys: HashSet<String>,
    pub max_delta_payload_bytes: usize,
    pub max_envelope_clock_skew_ms: i64,
    #[serde(deserialize_with = "deserialize_keys_or_vec")]
    pub transport_modes: HashSet<String>,
}

impl Default for SyncPolicyConfig {
    fn default() -> Self {
        Self {
            allowed_delta_operations: [
                "add_layer",
                "update_cursor",
                "pin_card",
                "voice_state",
                "dissolve_actor",
            ]
            .iter()
            .map(|s| (*s).to_string())
            .collect(),
            forbidden_operations: [
                "stt",
                "tts",
                "vision",
                "local_llm",
                "raw_audio",
                "raw_video",
                "inference_request",
                "inference_response",
            ]
            .iter()
            .map(|s| (*s).to_string())
            .collect(),
            heavy_compute_workloads: ["stt", "tts", "vision", "local_llm"]
                .iter()
                .map(|s| (*s).to_string())
                .collect(),
            forbidden_payload_keys: [
                "audiobuffer",
                "audio_buffer",
                "audiobytes",
                "audio_bytes",
                "pcm",
                "pcmframe",
                "pcm_frame",
                "videoframe",
                "video_frame",
                "rawframe",
                "raw_frame",
                "imagebytes",
                "image_bytes",
                "imagetensor",
                "image_tensor",
                "modelweights",
                "model_weights",
                "embeddingtensor",
                "embedding_tensor",
                "llmprompt",
                "llm_prompt",
                "llmcompletion",
                "llm_completion",
                "sttaudio",
                "stt_audio",
                "ttsaudio",
                "tts_audio",
                "visionframe",
                "vision_frame",
            ]
            .iter()
            .map(|s| (*s).to_string())
            .collect(),
            max_delta_payload_bytes: 16_384,
            max_envelope_clock_skew_ms: 300_000,
            transport_modes: ["local_only", "tailscale_p2p", "cloud_sync", "hybrid_failover"]
                .iter()
                .map(|s| (*s).to_string())
                .collect(),
        }
    }
}

fn extract_host(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.chars().any(|c| c.is_whitespace() || c.is_control())
        || trimmed.contains('@')
    {
        return None;
    }
    let cand = if let Some((_, rest)) = trimmed.split_once("://") {
        let authority = rest.split('/').next()?;
        if authority.is_empty() || authority.contains('@') {
            return None;
        }
        if authority.starts_with('[') {
            let end = authority.find(']')?;
            if end < 2 {
                return None;
            }
            let after = &authority[end + 1..];
            if !after.is_empty() {
                let port_str = after.strip_prefix(':')?;
                let port: u16 = port_str.parse().ok()?;
                if port == 0 {
                    return None;
                }
            }
            &authority[1..end]
        } else if authority.matches(':').count() == 1 {
            let (h, p) = authority.split_once(':')?;
            let port: u16 = p.parse().ok()?;
            if h.is_empty() || port == 0 {
                return None;
            }
            h
        } else if authority.contains(':') {
            return None;
        } else {
            authority
        }
    } else if trimmed.starts_with('[') {
        let end = trimmed.find(']')?;
        if end < 2 {
            return None;
        }
        let after = &trimmed[end + 1..];
        if !after.is_empty() {
            let port_str = after.strip_prefix(':')?;
            let port: u16 = port_str.parse().ok()?;
            if port == 0 {
                return None;
            }
        }
        &trimmed[1..end]
    } else if trimmed.matches(':').count() == 1 {
        let (h, p) = trimmed.split_once(':')?;
        let port: u16 = p.parse().ok()?;
        if h.is_empty() || port == 0 || h.contains('/') {
            return None;
        }
        h
    } else {
        if trimmed.contains('/') {
            return None;
        }
        trimmed
    };
    let cleaned = cand
        .trim_matches(|c| c == '[' || c == ']')
        .trim_end_matches('.')
        .to_ascii_lowercase();
    if cleaned.is_empty() {
        None
    } else {
        Some(cleaned)
    }
}

fn is_valid_dns_label(label: &str) -> bool {
    let b = label.as_bytes();
    if b.is_empty() || b.len() > 63 {
        return false;
    }
    if !b[0].is_ascii_alphanumeric() || !b[b.len() - 1].is_ascii_alphanumeric() {
        return false;
    }
    b.iter()
        .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'-')
}

fn is_valid_suffix_host(host: &str, suffix: &str) -> bool {
    let Some(prefix) = host.strip_suffix(suffix) else {
        return false;
    };
    !prefix.is_empty() && prefix.split('.').all(is_valid_dns_label)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PeerAddressClassification {
    pub ok: bool,
    pub host: Option<String>,
    pub network: String,
    pub reason: String,
}

pub fn classify_peer_address(address: &str) -> PeerAddressClassification {
    let Some(host) = extract_host(address) else {
        return PeerAddressClassification {
            ok: false,
            host: None,
            network: "invalid".into(),
            reason: "Malformed or empty peer address".into(),
        };
    };
    if host == "localhost" {
        return PeerAddressClassification {
            ok: true,
            host: Some(host),
            network: "loopback".into(),
            reason: "Loopback hostname".into(),
        };
    }

    let parts: Vec<&str> = host.split('.').collect();
    if parts.len() == 4 && parts.iter().all(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit())) {
        if parts.iter().any(|p| p.len() > 1 && p.starts_with('0')) {
            return PeerAddressClassification {
                ok: false,
                host: Some(host),
                network: "invalid".into(),
                reason: "Leading-zero IPv4 octet refused".into(),
            };
        }
        let Ok(v4) = host.parse::<Ipv4Addr>() else {
            return PeerAddressClassification {
                ok: false,
                host: Some(host),
                network: "invalid".into(),
                reason: "Invalid IPv4 address".into(),
            };
        };
        let o = v4.octets();
        // Tailscale CGNAT 100.64.0.0/10
        if o[0] == 100 && (o[1] & 0xc0) == 64 {
            return PeerAddressClassification {
                ok: true,
                host: Some(host),
                network: "tailscale_cgnat".into(),
                reason: "Tailscale CGNAT 100.64.0.0/10".into(),
            };
        }
        // RFC1918
        if o[0] == 10 || (o[0] == 172 && (16..=31).contains(&o[1])) || (o[0] == 192 && o[1] == 168) {
            return PeerAddressClassification {
                ok: true,
                host: Some(host),
                network: "lan_rfc1918".into(),
                reason: "RFC1918 LAN".into(),
            };
        }
        if o[0] == 127 {
            return PeerAddressClassification {
                ok: true,
                host: Some(host),
                network: "loopback".into(),
                reason: "IPv4 loopback".into(),
            };
        }
        return PeerAddressClassification {
            ok: false,
            host: Some(host.clone()),
            network: "public_or_disallowed_ipv4".into(),
            reason: format!("IPv4 {host} is outside Tailscale CGNAT, RFC1918 LAN, and loopback"),
        };
    }

    if host.contains(':') {
        let bare = host.split('%').next().unwrap_or(&host);
        let Ok(v6) = bare.parse::<Ipv6Addr>() else {
            return PeerAddressClassification {
                ok: false,
                host: Some(host),
                network: "invalid".into(),
                reason: "Invalid IPv6 address".into(),
            };
        };
        if v6.is_loopback() {
            return PeerAddressClassification {
                ok: true,
                host: Some(host),
                network: "loopback".into(),
                reason: "IPv6 loopback ::1".into(),
            };
        }
        let segs = v6.segments();
        // fd7a:115c:a1e0::/48
        if segs[0] == 0xfd7a && segs[1] == 0x115c && segs[2] == 0xa1e0 {
            return PeerAddressClassification {
                ok: true,
                host: Some(host),
                network: "tailscale_ipv6".into(),
                reason: "Tailscale IPv6 fd7a:115c:a1e0::/48".into(),
            };
        }
        return PeerAddressClassification {
            ok: false,
            host: Some(host.clone()),
            network: "public_or_disallowed_ipv6".into(),
            reason: format!("IPv6 {host} is outside Tailscale ULA and loopback"),
        };
    }

    if is_valid_suffix_host(&host, ".ts.net") {
        return PeerAddressClassification {
            ok: true,
            host: Some(host),
            network: "tailscale_magicdns".into(),
            reason: "Tailscale MagicDNS *.ts.net".into(),
        };
    }
    if is_valid_suffix_host(&host, ".local") {
        return PeerAddressClassification {
            ok: true,
            host: Some(host),
            network: "lan_mdns".into(),
            reason: "Local mDNS *.local".into(),
        };
    }
    PeerAddressClassification {
        ok: false,
        host: Some(host.clone()),
        network: "public_or_disallowed_host".into(),
        reason: format!("Host {host} is not Tailscale (*.ts.net), LAN (*.local), or loopback"),
    }
}

pub fn validate_local_mesh_address(address: &str) -> Result<PeerAddressClassification, PerceptionError> {
    let c = classify_peer_address(address);
    if !c.ok {
        return Err(PerceptionError::TransportAddressError { detail: c.reason });
    }
    Ok(c)
}

pub fn assert_no_heavy_compute_leak(
    delta: &Value,
    policy: &SyncPolicyConfig,
) -> Result<usize, PerceptionError> {
    let obj = delta
        .as_object()
        .ok_or_else(|| PerceptionError::HeavyComputeLeakBlocked {
            detail: "Sync delta must be an object".into(),
        })?;
    let op = obj
        .get("op")
        .and_then(|v| v.as_str())
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .ok_or_else(|| PerceptionError::HeavyComputeLeakBlocked {
            detail: "Sync delta missing required op".into(),
        })?;
    if policy.forbidden_operations.contains(op) || policy.heavy_compute_workloads.contains(op) {
        return Err(PerceptionError::HeavyComputeLeakBlocked {
            detail: format!("Operation '{op}' is a local_device workload and may never traverse sync"),
        });
    }
    if !policy.allowed_delta_operations.contains(op) {
        return Err(PerceptionError::HeavyComputeLeakBlocked {
            detail: format!("Operation '{op}' is not an allowed delta operation"),
        });
    }
    let empty_obj = Value::Object(Map::new());
    let payload = obj.get("payload").unwrap_or(&empty_obj);
    if !payload.is_object() {
        return Err(PerceptionError::HeavyComputeLeakBlocked {
            detail: "Sync delta payload must be an object".into(),
        });
    }

    fn walk(node: &Value, path: &str, depth: usize, policy: &SyncPolicyConfig) -> Result<(), PerceptionError> {
        if depth > 16 {
            return Err(PerceptionError::HeavyComputeLeakBlocked {
                detail: format!("Delta payload nesting too deep at {path}"),
            });
        }
        match node {
            Value::String(s) => {
                let low = s.to_ascii_lowercase();
                if (low.starts_with("data:audio/")
                    || low.starts_with("data:video/")
                    || low.starts_with("data:application/octet-stream"))
                    && low.contains(';')
                {
                    return Err(PerceptionError::HeavyComputeLeakBlocked {
                        detail: format!("Raw media data URI blocked at {path}"),
                    });
                }
            }
            Value::Array(arr) => {
                for (i, item) in arr.iter().enumerate() {
                    walk(item, &format!("{path}[{i}]"), depth + 1, policy)?;
                }
            }
            Value::Object(map) => {
                if let Some(wl) = map.get("workload").and_then(|v| v.as_str()) {
                    let exec = map.get("execution").and_then(|v| v.as_str());
                    if policy.heavy_compute_workloads.contains(&wl.to_ascii_lowercase())
                        && exec != Some("local_device")
                    {
                        return Err(PerceptionError::HeavyComputeLeakBlocked {
                            detail: format!("Heavy workload '{wl}' must stay execution='local_device'"),
                        });
                    }
                }
                for (k, v) in map {
                    let k_low = k.to_ascii_lowercase();
                    if policy
                        .forbidden_payload_keys
                        .iter()
                        .any(|fk| fk.eq_ignore_ascii_case(&k_low))
                    {
                        return Err(PerceptionError::HeavyComputeLeakBlocked {
                            detail: format!("Forbidden heavy-compute field '{k}' blocked at {path}.{k}"),
                        });
                    }
                    walk(v, &format!("{path}.{k}"), depth + 1, policy)?;
                }
            }
            _ => {}
        }
        Ok(())
    }

    walk(payload, "payload", 0, policy)?;
    let byte_len = canonicalize_json(payload).len();
    if byte_len > policy.max_delta_payload_bytes {
        return Err(PerceptionError::HeavyComputeLeakBlocked {
            detail: format!(
                "Delta payload ({byte_len} bytes) exceeds cap ({} bytes)",
                policy.max_delta_payload_bytes
            ),
        });
    }
    Ok(byte_len)
}

#[allow(clippy::too_many_arguments)]
pub fn issue_room_capability_token(
    room_id: &str,
    actor_id: &str,
    secret: &str,
    space_id: Option<&str>,
    actor_kind: &str,
    role: &str,
    capabilities: &[&str],
    issued_at: Option<u64>,
    expires_at: Option<u64>,
) -> Result<String, PerceptionError> {
    let now = issued_at.unwrap_or_else(now_ms_u64);
    let exp = expires_at.unwrap_or(now + 3_600_000);
    let mut caps: Vec<&str> = capabilities.to_vec();
    caps.sort_unstable();
    caps.dedup();
    let claims = json!({
        "v": SYNC_PROTOCOL_VERSION,
        "roomId": room_id,
        "spaceId": space_id.unwrap_or(room_id),
        "actorId": actor_id,
        "actorKind": actor_kind,
        "role": role,
        "capabilities": caps,
        "issuedAt": now,
        "expiresAt": exp,
    });
    let encoded = b64url_encode(canonicalize_json(&claims).as_bytes());
    let sig = hmac_sha256_hex(secret, format!("{CAPABILITY_TOKEN_PREFIX}.{encoded}").as_bytes())?;
    Ok(format!("{CAPABILITY_TOKEN_PREFIX}.{encoded}.{sig}"))
}

pub fn verify_room_capability_token(
    token: &str,
    secret: &str,
    expected_room_id: Option<&str>,
    required_capability: Option<&str>,
    now_ms: Option<u64>,
) -> Result<Value, PerceptionError> {
    let parts: Vec<&str> = token.split('.').collect();
    if parts.len() != 3 || parts[0] != CAPABILITY_TOKEN_PREFIX {
        return Err(PerceptionError::EnvelopeVerificationFailed {
            code: "MALFORMED_TOKEN".into(),
            detail: "Malformed capability token".into(),
        });
    }
    let expected_sig =
        hmac_sha256_hex(secret, format!("{CAPABILITY_TOKEN_PREFIX}.{}", parts[1]).as_bytes())?;
    if !ct_eq(parts[2].as_bytes(), expected_sig.as_bytes()) {
        return Err(PerceptionError::EnvelopeVerificationFailed {
            code: "INVALID_SIGNATURE".into(),
            detail: "Capability token signature mismatch".into(),
        });
    }
    let decoded = b64url_decode(parts[1])?;
    let claims: Value =
        serde_json::from_slice(&decoded).map_err(|e| PerceptionError::EnvelopeVerificationFailed {
            code: "MALFORMED_TOKEN".into(),
            detail: e.to_string(),
        })?;
    let ts = now_ms.unwrap_or_else(now_ms_u64);
    let exp = claims.get("expiresAt").and_then(|v| v.as_u64()).unwrap_or(0);
    if ts > exp {
        return Err(PerceptionError::EnvelopeVerificationFailed {
            code: "TOKEN_EXPIRED".into(),
            detail: "Capability token expired".into(),
        });
    }
    if let Some(exp_room) = expected_room_id {
        if claims.get("roomId").and_then(|v| v.as_str()) != Some(exp_room) {
            return Err(PerceptionError::EnvelopeVerificationFailed {
                code: "ROOM_MISMATCH".into(),
                detail: "Capability token room mismatch".into(),
            });
        }
    }
    if let Some(req_cap) = required_capability {
        let has_cap = claims
            .get("capabilities")
            .and_then(|v| v.as_array())
            .map(|arr| arr.iter().any(|c| c.as_str() == Some(req_cap)))
            .unwrap_or(false);
        if !has_cap {
            return Err(PerceptionError::EnvelopeVerificationFailed {
                code: "MISSING_CAPABILITY".into(),
                detail: format!("Missing capability '{req_cap}'"),
            });
        }
    }
    Ok(claims)
}

#[allow(clippy::too_many_arguments)]
pub fn sign_sync_envelope(
    delta: &Value,
    secret: &str,
    room_id: &str,
    actor_id: &str,
    space_id: Option<&str>,
    actor_kind: &str,
    made_by: Option<&str>,
    seq: u64,
    sent_at: Option<u64>,
    envelope_id: Option<&str>,
    capability_token: Option<&str>,
    policy: &SyncPolicyConfig,
) -> Result<Value, PerceptionError> {
    assert_no_heavy_compute_leak(delta, policy)?;
    let obj = delta
        .as_object()
        .ok_or_else(|| PerceptionError::InvalidInput {
            field: "delta".into(),
            detail: "delta must be a JSON object".into(),
        })?;
    let payload = obj
        .get("payload")
        .cloned()
        .unwrap_or_else(|| Value::Object(Map::new()));
    let payload_hash = format!("sha256:{}", sha256_hex(canonicalize_json(&payload).as_bytes()));
    let resolved_actor = obj
        .get("actorId")
        .and_then(|v| v.as_str())
        .unwrap_or(actor_id);
    let mut core = Map::new();
    core.insert("version".into(), json!(SYNC_PROTOCOL_VERSION));
    core.insert(
        "envelopeId".into(),
        json!(envelope_id.map(|s| s.to_string()).unwrap_or_else(|| format!("env:{seq}-{}", now_ms_u64()))),
    );
    core.insert(
        "roomId".into(),
        json!(obj.get("roomId").and_then(|v| v.as_str()).unwrap_or(room_id)),
    );
    core.insert(
        "spaceId".into(),
        json!(obj.get("spaceId").and_then(|v| v.as_str()).or(space_id).unwrap_or(room_id)),
    );
    core.insert("op".into(), obj["op"].clone());
    core.insert("actorId".into(), json!(resolved_actor));
    core.insert(
        "actorKind".into(),
        json!(obj.get("actorKind").and_then(|v| v.as_str()).unwrap_or(actor_kind)),
    );
    core.insert(
        "madeBy".into(),
        json!(obj.get("madeBy").and_then(|v| v.as_str()).or(made_by).unwrap_or(resolved_actor)),
    );
    core.insert("seq".into(), json!(seq));
    core.insert("sentAt".into(), json!(sent_at.unwrap_or_else(now_ms_u64)));
    core.insert("payloadHash".into(), json!(payload_hash));
    core.insert("payload".into(), payload);
    if let Some(tok) = capability_token {
        core.insert("capabilityToken".into(), json!(tok));
    }
    let core_val = Value::Object(core.clone());
    let sig = format!(
        "hmac-sha256:{}",
        hmac_sha256_hex(secret, canonicalize_json(&core_val).as_bytes())?
    );
    core.insert("signature".into(), json!(sig));
    Ok(Value::Object(core))
}

pub fn verify_sync_envelope(
    envelope: &Value,
    secret: &str,
    expected_room_id: Option<&str>,
    require_capability_token: bool,
    now_ms: Option<u64>,
    policy: &SyncPolicyConfig,
) -> Result<Value, PerceptionError> {
    let obj = envelope
        .as_object()
        .ok_or_else(|| PerceptionError::EnvelopeVerificationFailed {
            code: "MALFORMED_ENVELOPE".into(),
            detail: "Malformed envelope".into(),
        })?;
    if obj.get("version").and_then(|v| v.as_u64()) != Some(SYNC_PROTOCOL_VERSION) {
        return Err(PerceptionError::EnvelopeVerificationFailed {
            code: "MALFORMED_ENVELOPE".into(),
            detail: "Unsupported envelope version".into(),
        });
    }
    let sig = obj
        .get("signature")
        .and_then(|v| v.as_str())
        .and_then(|s| s.strip_prefix("hmac-sha256:"))
        .ok_or_else(|| PerceptionError::EnvelopeVerificationFailed {
            code: "MISSING_SIGNATURE".into(),
            detail: "Missing hmac-sha256 signature".into(),
        })?;
    let mut unsigned = obj.clone();
    unsigned.remove("signature");
    let unsigned_val = Value::Object(unsigned.clone());
    let expected_sig = hmac_sha256_hex(secret, canonicalize_json(&unsigned_val).as_bytes())?;
    if !ct_eq(sig.as_bytes(), expected_sig.as_bytes()) {
        return Err(PerceptionError::EnvelopeVerificationFailed {
            code: "INVALID_SIGNATURE".into(),
            detail: "Envelope HMAC signature mismatch".into(),
        });
    }
    let empty = Value::Object(Map::new());
    let payload = unsigned.get("payload").unwrap_or(&empty);
    let expected_hash = format!("sha256:{}", sha256_hex(canonicalize_json(payload).as_bytes()));
    let got_hash = unsigned
        .get("payloadHash")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    if !ct_eq(got_hash.as_bytes(), expected_hash.as_bytes()) {
        return Err(PerceptionError::EnvelopeVerificationFailed {
            code: "PAYLOAD_HASH_MISMATCH".into(),
            detail: "Payload hash mismatch".into(),
        });
    }
    if let Some(exp_room) = expected_room_id {
        if unsigned.get("roomId").and_then(|v| v.as_str()) != Some(exp_room) {
            return Err(PerceptionError::EnvelopeVerificationFailed {
                code: "ROOM_MISMATCH".into(),
                detail: "Envelope room mismatch".into(),
            });
        }
    }
    let ts = now_ms.unwrap_or_else(now_ms_u64) as i64;
    let sent_at = unsigned.get("sentAt").and_then(|v| v.as_i64()).unwrap_or(0);
    if (ts - sent_at).abs() > policy.max_envelope_clock_skew_ms {
        return Err(PerceptionError::EnvelopeVerificationFailed {
            code: "CLOCK_SKEW_EXCEEDED".into(),
            detail: "Clock skew exceeded".into(),
        });
    }
    if require_capability_token || unsigned.contains_key("capabilityToken") {
        let tok = unsigned
            .get("capabilityToken")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let room_check = expected_room_id.or_else(|| unsigned.get("roomId").and_then(|v| v.as_str()));
        let claims = verify_room_capability_token(tok, secret, room_check, Some("write"), Some(ts as u64))?;
        if claims.get("actorId") != unsigned.get("actorId") {
            return Err(PerceptionError::EnvelopeVerificationFailed {
                code: "ACTOR_MISMATCH".into(),
                detail: "Envelope actor does not match capability token".into(),
            });
        }
    }
    assert_no_heavy_compute_leak(&unsigned_val, policy)?;
    Ok(json!({ "ok": true, "envelope": envelope }))
}

pub type PeerSendFn = Arc<dyn Fn(&Value) -> Result<(), String> + Send + Sync>;

struct PeerEntry {
    address: String,
    network: String,
    online: bool,
    send_fn: Option<PeerSendFn>,
}

pub struct HybridSyncCoordinator {
    pub mode: String,
    pub room_id: String,
    pub actor_id: String,
    pub actor_kind: String,
    secret: Option<String>,
    policy: SyncPolicyConfig,
    pub active_transport: String,
    peers: HashMap<String, PeerEntry>,
    pub cloud_rows: VecDeque<Value>,
    seq: u64,
    capability: Option<String>,
}

impl HybridSyncCoordinator {
    pub fn new(
        mode: &str,
        room_id: &str,
        actor_id: &str,
        actor_kind: &str,
        secret: Option<String>,
        policy: SyncPolicyConfig,
    ) -> Result<Self, PerceptionError> {
        let low_mode = mode.to_ascii_lowercase();
        if !policy.transport_modes.contains(&low_mode) {
            return Err(PerceptionError::InvalidConfig {
                field: "mode".into(),
                detail: format!("Unknown transport mode '{mode}'"),
            });
        }
        let active_transport = match low_mode.as_str() {
            "local_only" => "local_only",
            "cloud_sync" => "cloud_sync",
            _ => "tailscale_p2p",
        }
        .to_string();
        let capability = if low_mode != "local_only" {
            if let Some(ref sec) = secret {
                Some(issue_room_capability_token(
                    room_id,
                    actor_id,
                    sec,
                    None,
                    actor_kind,
                    "member",
                    &["read", "write"],
                    None,
                    None,
                )?)
            } else {
                None
            }
        } else {
            None
        };
        Ok(Self {
            mode: low_mode,
            room_id: room_id.into(),
            actor_id: actor_id.into(),
            actor_kind: actor_kind.into(),
            secret,
            policy,
            active_transport,
            peers: HashMap::new(),
            cloud_rows: VecDeque::with_capacity(256),
            seq: 0,
            capability,
        })
    }

    pub fn add_peer(&mut self, peer_id: &str, address: &str, online: bool) -> Result<Value, PerceptionError> {
        self.add_peer_with_sender(peer_id, address, online, None)
    }

    pub fn add_peer_with_sender(
        &mut self,
        peer_id: &str,
        address: &str,
        online: bool,
        send_fn: Option<PeerSendFn>,
    ) -> Result<Value, PerceptionError> {
        if self.mode == "local_only" {
            return Err(PerceptionError::LocalOnlyPrivacyViolation {
                detail: "Cannot add remote peer in local_only mode".into(),
            });
        }
        let info = validate_local_mesh_address(address)?;
        self.peers.insert(
            peer_id.into(),
            PeerEntry {
                address: address.into(),
                network: info.network.clone(),
                online,
                send_fn,
            },
        );
        Ok(json!({
            "peer_id": peer_id,
            "address": address,
            "network": info.network,
            "status": if online { "connected" } else { "offline" },
        }))
    }

    pub fn send_delta(&mut self, delta: &Value) -> Result<Value, PerceptionError> {
        assert_no_heavy_compute_leak(delta, &self.policy)?;
        self.seq += 1;
        if self.mode == "local_only" {
            return Ok(json!({
                "ok": true,
                "transport": "local_only",
                "network_egress": false,
                "seq": self.seq,
                "delta": delta,
            }));
        }
        let sec = self
            .secret
            .as_deref()
            .ok_or_else(|| PerceptionError::EnvelopeVerificationFailed {
                code: "MISSING_SECRET".into(),
                detail: "Secret required for non-local transport".into(),
            })?;
        let env = sign_sync_envelope(
            delta,
            sec,
            &self.room_id,
            &self.actor_id,
            None,
            &self.actor_kind,
            None,
            self.seq,
            None,
            None,
            self.capability.as_deref(),
            &self.policy,
        )?;
        if self.active_transport == "tailscale_p2p" {
            let mut delivered = Vec::new();
            let mut failed_peers = Vec::new();
            for (pid, entry) in self.peers.iter_mut() {
                if !entry.online {
                    continue;
                }
                if let Some(ref sender) = entry.send_fn {
                    match sender(&env) {
                        Ok(()) => delivered.push(pid.clone()),
                        Err(err) => {
                            entry.online = false;
                            failed_peers.push(json!({
                                "peer_id": pid,
                                "address": entry.address,
                                "network": entry.network,
                                "error": err,
                            }));
                        }
                    }
                } else {
                    delivered.push(pid.clone());
                }
            }
            delivered.sort();
            if !delivered.is_empty() {
                return Ok(json!({
                    "ok": true,
                    "transport": "tailscale_p2p",
                    "delivered_to": delivered,
                    "failed_peers": failed_peers,
                    "envelope": env,
                }));
            }
            if self.mode == "hybrid_failover" {
                self.active_transport = "cloud_sync".into();
                if self.cloud_rows.len() >= 4096 {
                    self.cloud_rows.pop_front();
                }
                self.cloud_rows.push_back(env.clone());
                return Ok(json!({
                    "ok": true,
                    "transport": "cloud_sync",
                    "failovered_from": "tailscale_p2p",
                    "failed_peers": failed_peers,
                    "envelope": env,
                }));
            }
            return Ok(json!({
                "ok": false,
                "transport": "tailscale_p2p",
                "delivered_to": [],
                "failed_peers": failed_peers,
                "envelope": env,
            }));
        }
        if self.cloud_rows.len() >= 4096 {
            self.cloud_rows.pop_front();
        }
        self.cloud_rows.push_back(env.clone());
        Ok(json!({
            "ok": true,
            "transport": "cloud_sync",
            "envelope": env,
        }))
    }
}

// ===========================================================================
// 2. session_replay.py parity (wired directly to native crate::eval_layer_algebra!)
// ===========================================================================

fn validate_session_id(sid: &str) -> Result<String, PerceptionError> {
    let s = sid.trim();
    if s.is_empty()
        || s.len() > 128
        || s.contains("..")
        || s.contains('/')
        || s.contains('\\')
        || !s
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b':' | b'@' | b'-'))
    {
        return Err(PerceptionError::ReplayError {
            detail: format!("invalid session_id: {sid:?}"),
        });
    }
    Ok(s.to_string())
}

pub struct SessionReplayStore {
    base_dir: Option<PathBuf>,
    events: HashMap<String, Vec<Value>>,
    snapshots: HashMap<String, Value>,
}

impl SessionReplayStore {
    pub fn new(base_dir: Option<PathBuf>) -> Result<Self, PerceptionError> {
        let resolved = base_dir.map(expand_tilde);
        if let Some(ref dir) = resolved {
            fs::create_dir_all(dir).map_err(|e| PerceptionError::IoError {
                path: dir.display().to_string(),
                detail: e.to_string(),
            })?;
        }
        Ok(Self {
            base_dir: resolved,
            events: HashMap::new(),
            snapshots: HashMap::new(),
        })
    }

    fn events_path(&self, sid: &str) -> Option<PathBuf> {
        self.base_dir.as_ref().map(|d| d.join(format!("{sid}.events.ndjson")))
    }

    fn snapshot_path(&self, sid: &str) -> Option<PathBuf> {
        self.base_dir.as_ref().map(|d| d.join(format!("{sid}.snapshot.json")))
    }

    fn read_events(&mut self, sid: &str) -> Result<Vec<Value>, PerceptionError> {
        if let Some(p) = self.events_path(sid) {
            if p.is_file() {
                let raw = fs::read_to_string(&p).map_err(|e| PerceptionError::IoError {
                    path: p.display().to_string(),
                    detail: e.to_string(),
                })?;
                let mut out = Vec::new();
                for line in raw.lines() {
                    let t = line.trim();
                    if !t.is_empty() {
                        out.push(serde_json::from_str(t).map_err(|e| {
                            PerceptionError::SerializationError {
                                detail: e.to_string(),
                            }
                        })?);
                    }
                }
                self.events.insert(sid.into(), out.clone());
                return Ok(out);
            }
        }
        Ok(self.events.get(sid).cloned().unwrap_or_default())
    }

    fn read_snapshot(&mut self, sid: &str) -> Result<Option<Value>, PerceptionError> {
        if let Some(p) = self.snapshot_path(sid) {
            if p.is_file() {
                let raw = fs::read_to_string(&p).map_err(|e| PerceptionError::IoError {
                    path: p.display().to_string(),
                    detail: e.to_string(),
                })?;
                let snap: Value =
                    serde_json::from_str(&raw).map_err(|e| PerceptionError::SerializationError {
                        detail: e.to_string(),
                    })?;
                self.snapshots.insert(sid.into(), snap.clone());
                return Ok(Some(snap));
            }
        }
        Ok(self.snapshots.get(sid).cloned())
    }

    pub fn append_event(
        &mut self,
        session_id: &str,
        event_type: &str,
        actor_id: &str,
        payload: Map<String, Value>,
        ts_ms: Option<i64>,
    ) -> Result<Value, PerceptionError> {
        let sid = validate_session_id(session_id)?;
        if event_type.trim().is_empty() || actor_id.trim().is_empty() {
            return Err(PerceptionError::ReplayError {
                detail: "event_type and actor_id must be non-empty".into(),
            });
        }
        let existing = self.read_events(&sid)?;
        let seq = existing
            .last()
            .and_then(|e| e.get("seq").and_then(|v| v.as_u64()))
            .unwrap_or(0)
            + 1;
        let ev_ts = ts_ms.unwrap_or_else(|| now_ms_u64() as i64);
        let mut ev_map = Map::new();
        ev_map.insert("seq".into(), json!(seq));
        ev_map.insert("session_id".into(), json!(sid));
        ev_map.insert("ts_ms".into(), json!(ev_ts));
        ev_map.insert("event_type".into(), json!(event_type.trim()));
        ev_map.insert("actor_id".into(), json!(actor_id.trim()));
        ev_map.insert("payload".into(), Value::Object(payload));
        let identity = compute_identity(canonicalize_json(&Value::Object(ev_map.clone())).as_bytes(), "1f:");
        ev_map.insert("identity".into(), json!(identity));
        let event = Value::Object(ev_map);

        if let Some(p) = self.events_path(&sid) {
            let mut fh = OpenOptions::new()
                .create(true)
                .append(true)
                .write(true)
                .open(&p)
                .map_err(|e| PerceptionError::IoError {
                    path: p.display().to_string(),
                    detail: e.to_string(),
                })?;
            let line = serde_json::to_string(&event).map_err(|e| {
                PerceptionError::SerializationError {
                    detail: e.to_string(),
                }
            })?;
            writeln!(fh, "{line}").map_err(|e| PerceptionError::IoError {
                path: p.display().to_string(),
                detail: e.to_string(),
            })?;
        }
        self.events.entry(sid).or_default().push(event.clone());
        Ok(event)
    }

    pub fn save_session_snapshot(
        &mut self,
        session_id: &str,
        title: &str,
        state_dict: Map<String, Value>,
        saved_at_ms: Option<i64>,
    ) -> Result<Value, PerceptionError> {
        let sid = validate_session_id(session_id)?;
        let clean_title = if title.trim().is_empty() {
            sid.clone()
        } else {
            title.trim().to_string()
        };
        let ts = saved_at_ms.unwrap_or_else(|| now_ms_u64() as i64);
        let mut events = self.read_events(&sid)?;
        events.sort_by_key(|e| {
            (
                e.get("ts_ms").and_then(|v| v.as_i64()).unwrap_or(0),
                e.get("seq").and_then(|v| v.as_u64()).unwrap_or(0),
            )
        });
        let start_ms = events
            .first()
            .and_then(|e| e.get("ts_ms").and_then(|v| v.as_i64()))
            .unwrap_or(0);
        let end_ms = events
            .last()
            .and_then(|e| e.get("ts_ms").and_then(|v| v.as_i64()))
            .unwrap_or(0);
        let duration_ms = (end_ms - start_ms).max(0);

        let mut snap_map = Map::new();
        snap_map.insert("kind".into(), json!("space-layer-session-snapshot-v1"));
        snap_map.insert("session_id".into(), json!(sid));
        snap_map.insert("title".into(), json!(clean_title));
        snap_map.insert("saved_at_ms".into(), json!(ts));
        snap_map.insert("event_count".into(), json!(events.len()));
        snap_map.insert("start_ms".into(), json!(start_ms));
        snap_map.insert("end_ms".into(), json!(end_ms));
        snap_map.insert("duration_ms".into(), json!(duration_ms));
        snap_map.insert("state".into(), Value::Object(state_dict));
        let ident = compute_identity(
            canonicalize_json(&Value::Object(snap_map.clone())).as_bytes(),
            "1f:",
        );
        snap_map.insert("identity".into(), json!(ident));
        let snap = Value::Object(snap_map);

        if let Some(p) = self.snapshot_path(&sid) {
            let tmp = p.with_extension("json.tmp");
            let pretty = serde_json::to_string_pretty(&snap).map_err(|e| {
                PerceptionError::SerializationError {
                    detail: e.to_string(),
                }
            })?;
            fs::write(&tmp, pretty).map_err(|e| PerceptionError::IoError {
                path: tmp.display().to_string(),
                detail: e.to_string(),
            })?;
            fs::rename(&tmp, &p).map_err(|e| PerceptionError::IoError {
                path: p.display().to_string(),
                detail: e.to_string(),
            })?;
        }
        self.snapshots.insert(sid, snap.clone());
        Ok(snap)
    }

    pub fn list_saved_sessions(&mut self, limit: usize) -> Result<Vec<Value>, PerceptionError> {
        if limit == 0 {
            return Ok(Vec::new());
        }
        let mut records: HashMap<String, Value> = HashMap::new();
        if let Some(ref dir) = self.base_dir {
            if let Ok(rd) = fs::read_dir(dir) {
                for ent in rd.flatten() {
                    let p = ent.path();
                    if p.file_name()
                        .and_then(|n| n.to_str())
                        .map(|s| s.ends_with(".snapshot.json"))
                        .unwrap_or(false)
                    {
                        if let Ok(raw) = fs::read_to_string(&p) {
                            if let Ok(snap) = serde_json::from_str::<Value>(&raw) {
                                if let Some(sid) = snap.get("session_id").and_then(|v| v.as_str()) {
                                    records.insert(sid.to_string(), snap);
                                }
                            }
                        }
                    }
                }
            }
        }
        for (sid, snap) in &self.snapshots {
            records.insert(sid.clone(), snap.clone());
        }
        let mut out: Vec<(i64, String, Value)> = Vec::new();
        for (sid, snap) in records {
            let saved_at = snap.get("saved_at_ms").and_then(|v| v.as_i64()).unwrap_or(0);
            let mut evs = self.read_events(&sid)?;
            evs.sort_by_key(|e| {
                (
                    e.get("ts_ms").and_then(|v| v.as_i64()).unwrap_or(0),
                    e.get("seq").and_then(|v| v.as_u64()).unwrap_or(0),
                )
            });
            let ev_cnt = evs
                .len()
                .max(snap.get("event_count").and_then(|v| v.as_u64()).unwrap_or(0) as usize);
            let duration_ms = if evs.len() >= 2 {
                let s0 = evs.first().and_then(|e| e.get("ts_ms").and_then(|v| v.as_i64())).unwrap_or(0);
                let s1 = evs.last().and_then(|e| e.get("ts_ms").and_then(|v| v.as_i64())).unwrap_or(0);
                (s1 - s0).max(0)
            } else {
                snap.get("duration_ms").and_then(|v| v.as_i64()).unwrap_or(0)
            };
            out.push((
                saved_at,
                sid.clone(),
                json!({
                    "session_id": sid,
                    "title": snap.get("title").and_then(|v| v.as_str()).unwrap_or(&sid),
                    "saved_at_ms": saved_at,
                    "event_count": ev_cnt,
                    "duration_ms": duration_ms,
                    "identity": snap.get("identity"),
                }),
            ));
        }
        out.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
        Ok(out.into_iter().take(limit).map(|x| x.2).collect())
    }

    pub fn replay_session(
        &mut self,
        session_id: &str,
        at_ms: Option<i64>,
    ) -> Result<Value, PerceptionError> {
        let sid = validate_session_id(session_id)?;
        let mut timeline = self.read_events(&sid)?;
        let snap = self.read_snapshot(&sid)?;
        if timeline.is_empty() && snap.is_none() {
            return Err(PerceptionError::ReplayError {
                detail: format!("session not found: {sid}"),
            });
        }
        timeline.sort_by_key(|e| {
            (
                e.get("ts_ms").and_then(|v| v.as_i64()).unwrap_or(0),
                e.get("seq").and_then(|v| v.as_u64()).unwrap_or(0),
            )
        });
        let start_ms = timeline
            .first()
            .and_then(|e| e.get("ts_ms").and_then(|v| v.as_i64()))
            .unwrap_or(0);
        let end_ms = timeline
            .last()
            .and_then(|e| e.get("ts_ms").and_then(|v| v.as_i64()))
            .unwrap_or(0);
        let target_ms = at_ms.unwrap_or(end_ms);

        let mut layers: Vec<LayerNode> = Vec::new();
        let mut items: Vec<Map<String, Value>> = Vec::new();
        let mut custom_events: Vec<Value> = Vec::new();

        if timeline.is_empty() {
            if let Some(ref s) = snap {
                if let Some(st) = s.get("state").and_then(|v| v.as_object()) {
                    if let Some(ls) = st.get("layers") {
                        layers = serde_json::from_value(ls.clone()).unwrap_or_default();
                    }
                    if let Some(its) = st.get("items").and_then(|v| v.as_array()) {
                        for it in its {
                            if let Some(m) = it.as_object() {
                                items.push(m.clone());
                            }
                        }
                    }
                }
            }
        }

        let mut applied = 0usize;
        for ev in &timeline {
            let ev_ts = ev.get("ts_ms").and_then(|v| v.as_i64()).unwrap_or(0);
            if ev_ts > target_ms {
                break;
            }
            apply_replay_event(&mut layers, &mut items, ev, &mut custom_events)?;
            applied += 1;
        }
        layers.sort_by(|a, b| a.order.cmp(&b.order).then_with(|| a.id.cmp(&b.id)));
        let active_items: Vec<Value> = items
            .into_iter()
            .filter(|it| !it.get("deleted").and_then(|v| v.as_bool()).unwrap_or(false))
            .map(Value::Object)
            .collect();
        let active_strokes: Vec<Value> = active_items
            .iter()
            .filter(|it| it.get("kind").and_then(|v| v.as_str()) == Some("stroke"))
            .cloned()
            .collect();

        Ok(json!({
            "ok": true,
            "session_id": sid,
            "title": snap.as_ref().and_then(|s| s.get("title").and_then(|v| v.as_str())).unwrap_or(&sid),
            "start_ms": start_ms,
            "end_ms": end_ms,
            "at_ms": target_ms,
            "applied_events": applied,
            "total_events": timeline.len(),
            "layers": layers,
            "items": active_items,
            "strokes": active_strokes,
            "timeline": timeline,
            "custom_events": custom_events,
        }))
    }

    /// Unified session replay op dispatcher (`session_save`, `session_list`, `session_replay`, `append_event`).
    pub fn dispatch_session_op(
        &mut self,
        op: &str,
        args: &Map<String, Value>,
    ) -> Result<Value, PerceptionError> {
        match op.trim().to_ascii_lowercase().as_str() {
            "append_event" => {
                let sid = args.get("session_id").and_then(|v| v.as_str()).unwrap_or("");
                let etype = args.get("event_type").and_then(|v| v.as_str()).unwrap_or("");
                let actor = args.get("actor_id").and_then(|v| v.as_str()).unwrap_or("");
                let payload = args
                    .get("payload")
                    .and_then(|v| v.as_object())
                    .cloned()
                    .unwrap_or_default();
                let ts_ms = args.get("ts_ms").and_then(|v| v.as_i64());
                let ev = self.append_event(sid, etype, actor, payload, ts_ms)?;
                Ok(json!({ "ok": true, "op": "append_event", "event": ev }))
            }
            "session_save" => {
                let sid = args.get("session_id").and_then(|v| v.as_str()).unwrap_or("");
                let title = args.get("title").and_then(|v| v.as_str()).unwrap_or("");
                let state = args
                    .get("state")
                    .and_then(|v| v.as_object())
                    .cloned()
                    .unwrap_or_default();
                let saved_at = args.get("saved_at_ms").and_then(|v| v.as_i64());
                let snap = self.save_session_snapshot(sid, title, state, saved_at)?;
                Ok(json!({ "ok": true, "op": "session_save", "snapshot": snap }))
            }
            "session_list" => {
                let limit = args.get("limit").and_then(|v| v.as_u64()).unwrap_or(50) as usize;
                let sessions = self.list_saved_sessions(limit)?;
                Ok(json!({ "ok": true, "op": "session_list", "sessions": sessions }))
            }
            "session_replay" => {
                let sid = args.get("session_id").and_then(|v| v.as_str()).unwrap_or("");
                let at_ms = args.get("at_ms").and_then(|v| v.as_i64());
                self.replay_session(sid, at_ms)
            }
            other => Err(PerceptionError::ReplayError {
                detail: format!("unknown session op '{other}'"),
            }),
        }
    }
}

fn ensure_replay_layer(layers: &mut Vec<LayerNode>, layer_id: &str, space_id: &str, actor_id: &str) {
    if layers.iter().any(|l| l.id == layer_id) {
        return;
    }
    let order = layers.len() as i64;
    layers.push(LayerNode {
        id: layer_id.into(),
        space_id: space_id.into(),
        title: layer_id.into(),
        parent_id: None,
        visible: true,
        opacity: 1.0,
        blend_mode: "normal".into(),
        locked: false,
        selected: false,
        order,
        look_ref: None,
        actor_id: Some(actor_id.into()),
        made_by: Some(actor_id.into()),
        is_group: false,
        solo: false,
        merged_from_layers: vec![],
        archived: false,
        metadata: Map::new(),
    });
}

fn apply_replay_event(
    layers: &mut Vec<LayerNode>,
    items: &mut Vec<Map<String, Value>>,
    ev: &Value,
    custom_events: &mut Vec<Value>,
) -> Result<(), PerceptionError> {
    let etype = ev
        .get("event_type")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    let actor_id = ev
        .get("actor_id")
        .and_then(|v| v.as_str())
        .unwrap_or("actor:unknown");
    let empty_map = Map::new();
    let payload = ev
        .get("payload")
        .and_then(|v| v.as_object())
        .unwrap_or(&empty_map);
    let ts_s = ev.get("ts_ms").and_then(|v| v.as_f64()).unwrap_or(0.0) / 1000.0;
    let seq = ev.get("seq").and_then(|v| v.as_u64()).unwrap_or(0);

    let algebra_op = match etype.as_str() {
        "layer_set_opacity" | "set_opacity" => Some("set_opacity"),
        "layer_select" | "select_layers" => Some("select_layers"),
        "layer_merge" | "merge_layers" => Some("merge_layers"),
        "layer_flatten" | "flatten_layers" => Some("flatten_layers"),
        "layer_group" | "group_layers" => Some("group_layers"),
        "layer_duplicate" | "duplicate_layer" => Some("duplicate_layer"),
        "layer_reorder" | "reorder_layers" => Some("reorder_layers"),
        "layer_view_all" | "view_all" => Some("view_all"),
        "layer_set_look" | "set_layer_look" => Some("set_layer_look"),
        _ => None,
    };
    if let Some(op) = algebra_op {
        let mut req_map = payload.clone();
        req_map.insert("op".into(), json!(op));
        req_map.insert(
            "layers".into(),
            serde_json::to_value(&*layers).map_err(|e| PerceptionError::SerializationError {
                detail: e.to_string(),
            })?,
        );
        req_map.insert(
            "items".into(),
            serde_json::to_value(&*items).map_err(|e| PerceptionError::SerializationError {
                detail: e.to_string(),
            })?,
        );
        req_map.insert("now".into(), json!(ts_s));
        let req: LayerAlgebraRequest =
            serde_json::from_value(Value::Object(req_map)).map_err(|e| {
                PerceptionError::ReplayError {
                    detail: format!("invalid layer algebra payload: {e}"),
                }
            })?;
        let res = eval_layer_algebra(&req).map_err(|e| PerceptionError::ReplayError { detail: e })?;
        *layers = res.layers;
        *items = res.items;
        return Ok(());
    }

    match etype.as_str() {
        "session_init" => {
            *layers = payload
                .get("layers")
                .cloned()
                .and_then(|v| serde_json::from_value(v).ok())
                .unwrap_or_default();
            *items = payload
                .get("items")
                .and_then(|v| v.as_array())
                .map(|arr| arr.iter().filter_map(|x| x.as_object().cloned()).collect())
                .unwrap_or_default();
        }
        "layer_create" => {
            let lid = payload
                .get("layer_id")
                .or_else(|| payload.get("id"))
                .and_then(|v| v.as_str())
                .map(|s| s.to_string())
                .unwrap_or_else(|| format!("layer:{actor_id}"));
            if !layers.iter().any(|l| l.id == lid) {
                layers.push(LayerNode {
                    id: lid.clone(),
                    space_id: payload.get("space_id").and_then(|v| v.as_str()).unwrap_or("default").into(),
                    title: payload.get("title").and_then(|v| v.as_str()).unwrap_or(&lid).into(),
                    parent_id: payload.get("parent_id").and_then(|v| v.as_str()).map(|s| s.into()),
                    visible: payload.get("visible").and_then(|v| v.as_bool()).unwrap_or(true),
                    opacity: payload.get("opacity").and_then(|v| v.as_f64()).unwrap_or(1.0),
                    blend_mode: payload.get("blend_mode").and_then(|v| v.as_str()).unwrap_or("normal").into(),
                    locked: payload.get("locked").and_then(|v| v.as_bool()).unwrap_or(false),
                    selected: payload.get("selected").and_then(|v| v.as_bool()).unwrap_or(false),
                    order: payload.get("order").and_then(|v| v.as_i64()).unwrap_or(layers.len() as i64),
                    look_ref: payload.get("look_ref").and_then(|v| v.as_str()).map(|s| s.into()),
                    actor_id: Some(actor_id.into()),
                    made_by: Some(actor_id.into()),
                    is_group: payload.get("is_group").and_then(|v| v.as_bool()).unwrap_or(false),
                    solo: payload.get("solo").and_then(|v| v.as_bool()).unwrap_or(false),
                    merged_from_layers: vec![],
                    archived: false,
                    metadata: payload.get("metadata").and_then(|v| v.as_object()).cloned().unwrap_or_default(),
                });
            }
        }
        "layer_set_visible" => {
            let lid = payload.get("layer_id").and_then(|v| v.as_str()).unwrap_or("");
            let vis = payload.get("visible").and_then(|v| v.as_bool()).unwrap_or(true);
            for l in layers.iter_mut() {
                if l.id == lid {
                    l.visible = vis;
                }
            }
            for it in items.iter_mut() {
                if it.get("layer_id").and_then(|v| v.as_str()) == Some(lid)
                    && !it.get("deleted").and_then(|v| v.as_bool()).unwrap_or(false)
                {
                    it.insert("hidden".into(), json!(!vis));
                }
            }
        }
        "layer_set_solo" => {
            let lid = payload.get("layer_id").and_then(|v| v.as_str()).unwrap_or("");
            let solo = payload.get("solo").and_then(|v| v.as_bool()).unwrap_or(true);
            if let Some(sid) = layers.iter().find(|l| l.id == lid).map(|l| l.space_id.clone()) {
                for l in layers.iter_mut() {
                    if l.space_id != sid || l.archived {
                        continue;
                    }
                    l.solo = solo && l.id == lid;
                    l.visible = !solo || l.id == lid;
                }
            }
        }
        "layer_set_locked" => {
            let lid = payload.get("layer_id").and_then(|v| v.as_str()).unwrap_or("");
            let locked = payload.get("locked").and_then(|v| v.as_bool()).unwrap_or(false);
            for l in layers.iter_mut() {
                if l.id == lid {
                    l.locked = locked;
                }
            }
        }
        "layer_set_blend_mode" => {
            let lid = payload.get("layer_id").and_then(|v| v.as_str()).unwrap_or("");
            let bm = payload
                .get("blend_mode")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
                .unwrap_or("normal");
            for l in layers.iter_mut() {
                if l.id == lid {
                    l.blend_mode = bm.into();
                }
            }
        }
        "stroke_add" | "stroke" | "item_place" | "item_add" => {
            let is_stroke = etype == "stroke_add" || etype == "stroke";
            let item_id = payload
                .get("item_id")
                .or_else(|| payload.get("id"))
                .and_then(|v| v.as_str())
                .map(|s| s.to_string())
                .unwrap_or_else(|| format!("item:{seq}"));
            let space_id = payload.get("space_id").and_then(|v| v.as_str()).unwrap_or("default");
            let layer_id = payload
                .get("layer_id")
                .and_then(|v| v.as_str())
                .unwrap_or("layer:default");
            ensure_replay_layer(layers, layer_id, space_id, actor_id);
            let mut item_payload = payload
                .get("payload")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            for k in ["points", "color", "width", "height", "x", "y", "stroke_width", "text", "url", "opacity"] {
                if let Some(v) = payload.get(k) {
                    item_payload.entry(k).or_insert_with(|| v.clone());
                }
            }
            let mut rec = Map::new();
            rec.insert("item_id".into(), json!(item_id));
            rec.insert("space_id".into(), json!(space_id));
            rec.insert("layer_id".into(), json!(layer_id));
            rec.insert("actor_id".into(), json!(payload.get("actor_id").and_then(|v| v.as_str()).unwrap_or(actor_id)));
            rec.insert("actor_kind".into(), json!(payload.get("actor_kind").and_then(|v| v.as_str()).unwrap_or("actor")));
            rec.insert("made_by".into(), json!(payload.get("made_by").and_then(|v| v.as_str()).unwrap_or(actor_id)));
            rec.insert("kind".into(), json!(if is_stroke { "stroke" } else { payload.get("kind").and_then(|v| v.as_str()).unwrap_or("item") }));
            rec.insert("payload".into(), Value::Object(item_payload));
            rec.insert("hidden".into(), json!(payload.get("hidden").and_then(|v| v.as_bool()).unwrap_or(false)));
            rec.insert("deleted".into(), json!(false));
            rec.insert("version".into(), json!(payload.get("version").and_then(|v| v.as_i64()).unwrap_or(1)));
            rec.insert("updated_at".into(), json!(ts_s));
            for k in ["x", "y", "width", "height"] {
                if let Some(v) = payload.get(k) {
                    rec.insert(k.into(), v.clone());
                }
            }
            if let Some(pos) = items
                .iter()
                .position(|it| it.get("item_id").and_then(|v| v.as_str()) == Some(&item_id))
            {
                items[pos] = rec;
            } else {
                items.push(rec);
            }
        }
        "item_move" | "item_resize" | "item_update" | "stroke_update" => {
            let item_id = payload
                .get("item_id")
                .or_else(|| payload.get("id"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            for it in items.iter_mut() {
                if it.get("item_id").and_then(|v| v.as_str()) == Some(item_id)
                    && !it.get("deleted").and_then(|v| v.as_bool()).unwrap_or(false)
                {
                    let mut nested = it
                        .get("payload")
                        .and_then(|v| v.as_object())
                        .cloned()
                        .unwrap_or_default();
                    if let Some(patch_obj) = payload.get("payload").and_then(|v| v.as_object()) {
                        for (pk, pv) in patch_obj {
                            nested.insert(pk.clone(), pv.clone());
                        }
                    }
                    for k in [
                        "x",
                        "y",
                        "width",
                        "height",
                        "color",
                        "text",
                        "points",
                        "stroke_width",
                        "opacity",
                        "url",
                    ] {
                        if let Some(v) = payload.get(k) {
                            nested.insert(k.into(), v.clone());
                            if matches!(k, "x" | "y" | "width" | "height") {
                                it.insert(k.into(), v.clone());
                            }
                        }
                    }
                    if let Some(hidden) = payload.get("hidden").and_then(|v| v.as_bool()) {
                        it.insert("hidden".into(), json!(hidden));
                    }
                    it.insert("payload".into(), Value::Object(nested));
                    if let Some(new_lid) = payload.get("layer_id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                        let sid = it.get("space_id").and_then(|v| v.as_str()).unwrap_or("default").to_string();
                        ensure_replay_layer(layers, new_lid, &sid, actor_id);
                        it.insert("layer_id".into(), json!(new_lid));
                    }
                    let ver = it.get("version").and_then(|v| v.as_i64()).unwrap_or(1) + 1;
                    it.insert("version".into(), json!(ver));
                    it.insert("updated_at".into(), json!(ts_s));
                }
            }
        }
        "item_remove" | "item_delete" | "stroke_remove" | "stroke_erase" => {
            let item_id = payload
                .get("item_id")
                .or_else(|| payload.get("id"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            for it in items.iter_mut() {
                if it.get("item_id").and_then(|v| v.as_str()) == Some(item_id) {
                    it.insert("deleted".into(), json!(true));
                    let ver = it.get("version").and_then(|v| v.as_i64()).unwrap_or(1) + 1;
                    it.insert("version".into(), json!(ver));
                    it.insert("updated_at".into(), json!(ts_s));
                }
            }
        }
        _ => custom_events.push(ev.clone()),
    }
    Ok(())
}

// ===========================================================================
// 3. cursor_comment_hub.py parity
// ===========================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CursorCommentsPolicy {
    pub allowed_actor_kinds: HashSet<String>,
    pub allowed_surface_kinds: HashSet<String>,
    pub allowed_anchor_kinds: HashSet<String>,
    pub allowed_thread_states: HashSet<String>,
    pub max_comment_chars: usize,
    pub allowed_hosts: HashSet<String>,
}

impl Default for CursorCommentsPolicy {
    fn default() -> Self {
        Self {
            allowed_actor_kinds: ["person", "agent", "script", "device", "system"]
                .iter()
                .map(|s| (*s).to_string())
                .collect(),
            allowed_surface_kinds: [
                "document",
                "code_editor",
                "browser",
                "terminal",
                "timeline",
                "screen_layer",
                "file_grid",
                "board",
            ]
            .iter()
            .map(|s| (*s).to_string())
            .collect(),
            allowed_anchor_kinds: [
                "cursor_point",
                "element_id",
                "text_span",
                "timeline_ms",
                "region_box",
            ]
            .iter()
            .map(|s| (*s).to_string())
            .collect(),
            allowed_thread_states: ["open", "acknowledged", "resolved"]
                .iter()
                .map(|s| (*s).to_string())
                .collect(),
            max_comment_chars: 4000,
            allowed_hosts: ["127.0.0.1", "localhost"]
                .iter()
                .map(|s| (*s).to_string())
                .collect(),
        }
    }
}

pub struct CursorCommentHub {
    pub policy: CursorCommentsPolicy,
    expected_token: Option<String>,
    allowed_origins: Option<HashSet<String>>,
    state_path: Option<PathBuf>,
    seq: u64,
    threads: HashMap<String, Value>,
    surface_index: HashMap<String, Vec<String>>,
    cursor_positions: HashMap<(String, String), Value>,
}

impl CursorCommentHub {
    pub fn new(
        mut policy: CursorCommentsPolicy,
        expected_token: Option<String>,
        allowed_origins: Option<HashSet<String>>,
    ) -> Self {
        policy.allowed_hosts = policy
            .allowed_hosts
            .into_iter()
            .map(|h| h.trim().to_ascii_lowercase())
            .collect();
        Self {
            policy,
            expected_token,
            allowed_origins: allowed_origins
                .map(|set| set.into_iter().map(|o| o.trim().to_ascii_lowercase()).collect()),
            state_path: None,
            seq: 0,
            threads: HashMap::new(),
            surface_index: HashMap::new(),
            cursor_positions: HashMap::new(),
        }
    }

    pub fn with_state_path(mut self, path: impl AsRef<Path>) -> Self {
        self.state_path = Some(expand_tilde(path));
        self
    }

    pub fn save_state(&self) -> Result<Option<PathBuf>, PerceptionError> {
        let Some(ref p) = self.state_path else {
            return Ok(None);
        };
        if let Some(parent) = p.parent() {
            fs::create_dir_all(parent).map_err(|e| PerceptionError::IoError {
                path: parent.display().to_string(),
                detail: e.to_string(),
            })?;
        }
        let cursors_vec: Vec<Value> = self.cursor_positions.values().cloned().collect();
        let doc = json!({
            "seq": self.seq,
            "threads": self.threads,
            "surface_index": self.surface_index,
            "cursor_positions": cursors_vec,
        });
        let pretty = serde_json::to_string_pretty(&doc).map_err(|e| {
            PerceptionError::SerializationError {
                detail: e.to_string(),
            }
        })?;
        let tmp = p.with_extension("json.tmp");
        fs::write(&tmp, pretty).map_err(|e| PerceptionError::IoError {
            path: tmp.display().to_string(),
            detail: e.to_string(),
        })?;
        fs::rename(&tmp, p).map_err(|e| PerceptionError::IoError {
            path: p.display().to_string(),
            detail: e.to_string(),
        })?;
        Ok(Some(p.clone()))
    }

    pub fn load_state(&mut self) -> Result<bool, PerceptionError> {
        let Some(ref p) = self.state_path else {
            return Ok(false);
        };
        if !p.exists() {
            return Ok(false);
        }
        let raw = fs::read_to_string(p).map_err(|e| PerceptionError::IoError {
            path: p.display().to_string(),
            detail: e.to_string(),
        })?;
        let doc: Value = serde_json::from_str(&raw).map_err(|e| {
            PerceptionError::SerializationError {
                detail: e.to_string(),
            }
        })?;
        self.seq = doc.get("seq").and_then(|v| v.as_u64()).unwrap_or(0);
        self.threads = doc
            .get("threads")
            .and_then(|v| v.as_object())
            .map(|m| m.iter().map(|(k, v)| (k.clone(), v.clone())).collect())
            .unwrap_or_default();
        self.surface_index = doc
            .get("surface_index")
            .and_then(|v| v.as_object())
            .map(|m| {
                m.iter()
                    .map(|(k, v)| {
                        let ids = v
                            .as_array()
                            .map(|a| {
                                a.iter()
                                    .filter_map(|x| x.as_str().map(|s| s.to_string()))
                                    .collect()
                            })
                            .unwrap_or_default();
                        (k.clone(), ids)
                    })
                    .collect()
            })
            .unwrap_or_default();
        self.cursor_positions.clear();
        if let Some(arr) = doc.get("cursor_positions").and_then(|v| v.as_array()) {
            for row in arr {
                if let (Some(sid), Some(aid)) = (
                    row.get("surface_id").and_then(|v| v.as_str()),
                    row.get("actor_id").and_then(|v| v.as_str()),
                ) {
                    self.cursor_positions
                        .insert((sid.to_string(), aid.to_string()), row.clone());
                }
            }
        }
        Ok(true)
    }

    pub fn verify_request_guard(
        &self,
        token: Option<&str>,
        host: Option<&str>,
        origin: Option<&str>,
    ) -> Result<(), PerceptionError> {
        if let Some(ref exp) = self.expected_token {
            let ok = token
                .map(|t| ct_eq(t.as_bytes(), exp.as_bytes()))
                .unwrap_or(false);
            if !ok {
                return Err(PerceptionError::CursorCommentError {
                    code: "unauthorized_request".into(),
                    detail: "bad_token".into(),
                });
            }
        }
        if let Some(h) = host {
            let bare = h.split(':').next().unwrap_or("").trim().to_ascii_lowercase();
            if !self.policy.allowed_hosts.contains(&bare) {
                return Err(PerceptionError::CursorCommentError {
                    code: "unauthorized_request".into(),
                    detail: format!("disallowed_host: {h}"),
                });
            }
        }
        if let Some(ref origins) = self.allowed_origins {
            let norm = origin.unwrap_or("").trim().to_ascii_lowercase();
            if !origins.contains(&norm) {
                return Err(PerceptionError::CursorCommentError {
                    code: "unauthorized_request".into(),
                    detail: format!("disallowed_origin: {norm}"),
                });
            }
        }
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn track_cursor(
        &mut self,
        surface_id: &str,
        surface_kind: &str,
        actor_id: &str,
        actor_kind: &str,
        x: f64,
        y: f64,
        element_id: Option<&str>,
        ts_ms: Option<u64>,
    ) -> Result<Value, PerceptionError> {
        check_finite(x, "x")?;
        check_finite(y, "y")?;
        let sk = surface_kind.trim().to_ascii_lowercase();
        let ak = actor_kind.trim().to_ascii_lowercase();
        if !self.policy.allowed_surface_kinds.contains(&sk) {
            return Err(PerceptionError::CursorCommentError {
                code: "unsupported_surface_kind".into(),
                detail: surface_kind.into(),
            });
        }
        if !self.policy.allowed_actor_kinds.contains(&ak) {
            return Err(PerceptionError::CursorCommentError {
                code: "unknown_actor_kind".into(),
                detail: actor_kind.into(),
            });
        }
        let row = json!({
            "surface_id": surface_id,
            "surface_kind": sk,
            "actor_id": actor_id,
            "actor_kind": ak,
            "x": x,
            "y": y,
            "element_id": element_id,
            "ts_ms": ts_ms.unwrap_or_else(now_ms_u64),
        });
        self.cursor_positions
            .insert((surface_id.into(), actor_id.into()), row.clone());
        Ok(row)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn add_comment(
        &mut self,
        surface_id: &str,
        surface_kind: &str,
        body: &str,
        anchor_kind: &str,
        anchor_payload: Map<String, Value>,
        actor_id: &str,
        actor_kind: &str,
        target_actor_id: Option<&str>,
        spoken_turn: bool,
        ts_ms: Option<u64>,
    ) -> Result<Value, PerceptionError> {
        let sk = surface_kind.trim().to_ascii_lowercase();
        let ak_anchor = anchor_kind.trim().to_ascii_lowercase();
        let ak = actor_kind.trim().to_ascii_lowercase();
        let aid = actor_id.trim();
        if !self.policy.allowed_surface_kinds.contains(&sk) {
            return Err(PerceptionError::CursorCommentError {
                code: "unsupported_surface_kind".into(),
                detail: surface_kind.into(),
            });
        }
        if !self.policy.allowed_anchor_kinds.contains(&ak_anchor) {
            return Err(PerceptionError::CursorCommentError {
                code: "unsupported_anchor_kind".into(),
                detail: anchor_kind.into(),
            });
        }
        if aid.is_empty() || !self.policy.allowed_actor_kinds.contains(&ak) {
            return Err(PerceptionError::CursorCommentError {
                code: "unknown_actor_kind".into(),
                detail: actor_kind.into(),
            });
        }
        let cleaned = body.trim();
        if cleaned.is_empty() {
            return Err(PerceptionError::CursorCommentError {
                code: "empty_comment_body".into(),
                detail: "Comment body cannot be empty".into(),
            });
        }
        if cleaned.chars().count() > self.policy.max_comment_chars {
            return Err(PerceptionError::CursorCommentError {
                code: "comment_too_long".into(),
                detail: format!("exceeds max_comment_chars {}", self.policy.max_comment_chars),
            });
        }
        self.seq += 1;
        let thread_id = format!("thread-{}", self.seq);
        let now = ts_ms.unwrap_or_else(now_ms_u64);
        let receipt_doc = json!({
            "thread_id": thread_id,
            "surface_id": surface_id,
            "anchor_kind": ak_anchor,
            "anchor": anchor_payload,
            "body": cleaned,
            "actor_id": aid,
        });
        let receipt = sha256_hex(canonicalize_json_python_default(&receipt_doc).as_bytes());
        let thread = json!({
            "thread_id": thread_id,
            "surface_id": surface_id,
            "surface_kind": sk,
            "state": "open",
            "anchor_kind": ak_anchor,
            "anchor": anchor_payload,
            "target_actor_id": target_actor_id,
            "messages": [{
                "message_id": format!("{thread_id}-m1"),
                "body": cleaned,
                "spoken_turn": spoken_turn,
                "made_by": { "actor_id": aid, "actor_kind": ak },
                "ts_ms": now,
            }],
            "receipt_sha256": receipt,
            "created_ms": now,
            "updated_ms": now,
        });
        self.threads.insert(thread_id.clone(), thread.clone());
        self.surface_index
            .entry(surface_id.into())
            .or_default()
            .push(thread_id);
        Ok(thread)
    }

    pub fn speak_to_cursor(
        &mut self,
        surface_id: &str,
        target_cursor_actor_id: &str,
        utterance: &str,
        speaker_actor_id: &str,
        speaker_actor_kind: &str,
        ts_ms: Option<u64>,
    ) -> Result<Value, PerceptionError> {
        let cursor = self
            .cursor_positions
            .get(&(surface_id.into(), target_cursor_actor_id.into()))
            .cloned()
            .ok_or_else(|| PerceptionError::CursorCommentError {
                code: "target_cursor_not_found".into(),
                detail: format!("cursor '{target_cursor_actor_id}' not active on '{surface_id}'"),
            })?;
        let mut anchor = Map::new();
        anchor.insert("x".into(), cursor["x"].clone());
        anchor.insert("y".into(), cursor["y"].clone());
        anchor.insert("cursor_actor_id".into(), json!(target_cursor_actor_id));
        if let Some(el) = cursor.get("element_id").filter(|v| !v.is_null()) {
            anchor.insert("element_id".into(), el.clone());
        }
        let sk = cursor["surface_kind"].as_str().unwrap_or("document").to_string();
        let thread = self.add_comment(
            surface_id,
            &sk,
            utterance,
            "cursor_point",
            anchor,
            speaker_actor_id,
            speaker_actor_kind,
            Some(target_cursor_actor_id),
            true,
            ts_ms,
        )?;
        Ok(json!({
            "dispatched": true,
            "target_cursor": cursor,
            "thread": thread,
            "dispatch_envelope": {
                "route": "cursor_voice_directive",
                "target_actor_id": target_cursor_actor_id,
                "surface_id": surface_id,
                "surface_kind": sk,
                "coords": { "x": cursor["x"], "y": cursor["y"] },
                "element_id": cursor["element_id"],
                "utterance": utterance.trim(),
                "thread_id": thread["thread_id"],
                "made_by": { "actor_id": speaker_actor_id, "actor_kind": speaker_actor_kind },
            }
        }))
    }

    pub fn reply_comment(
        &mut self,
        thread_id: &str,
        body: &str,
        actor_id: &str,
        actor_kind: &str,
        spoken_turn: bool,
        next_state: Option<&str>,
        ts_ms: Option<u64>,
    ) -> Result<Value, PerceptionError> {
        let cleaned = body.trim();
        if cleaned.is_empty() {
            return Err(PerceptionError::CursorCommentError {
                code: "empty_comment_body".into(),
                detail: "Comment body cannot be empty".into(),
            });
        }
        let ak = actor_kind.trim().to_ascii_lowercase();
        let aid = actor_id.trim();
        if aid.is_empty() || !self.policy.allowed_actor_kinds.contains(&ak) {
            return Err(PerceptionError::CursorCommentError {
                code: "unknown_actor_kind".into(),
                detail: actor_kind.into(),
            });
        }
        let thread = self.threads.get_mut(thread_id).ok_or_else(|| {
            PerceptionError::CursorCommentError {
                code: "thread_not_found".into(),
                detail: thread_id.into(),
            }
        })?;
        let now = ts_ms.unwrap_or_else(now_ms_u64);
        let msgs = thread
            .get_mut("messages")
            .and_then(|v| v.as_array_mut())
            .ok_or_else(|| PerceptionError::CursorCommentError {
                code: "corrupt_thread".into(),
                detail: "thread missing messages array".into(),
            })?;
        let msg_num = msgs.len() + 1;
        msgs.push(json!({
            "message_id": format!("{thread_id}-m{msg_num}"),
            "body": cleaned,
            "spoken_turn": spoken_turn,
            "made_by": { "actor_id": aid, "actor_kind": ak },
            "ts_ms": now,
        }));
        if let Some(st) = next_state {
            if self.policy.allowed_thread_states.contains(st) {
                thread["state"] = json!(st);
            }
        }
        thread["updated_ms"] = json!(now);
        Ok(thread.clone())
    }

    pub fn list_surface_threads(&self, surface_id: &str) -> Vec<Value> {
        self.surface_index
            .get(surface_id)
            .map(|ids| {
                ids.iter()
                    .filter_map(|tid| self.threads.get(tid).cloned())
                    .collect()
            })
            .unwrap_or_default()
    }
}

// ===========================================================================
// 4. workspace_cursors.py parity
// ===========================================================================

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct CoordBounds {
    pub min_x: f64,
    pub max_x: f64,
    pub min_y: f64,
    pub max_y: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkspaceCursorPolicy {
    pub supported_surface_kinds: HashSet<String>,
    pub allowed_actor_kinds: HashSet<String>,
    pub coordinate_modes: HashMap<String, CoordBounds>,
    pub stale_ttl_ms: f64,
    pub coalesce_epsilon: f64,
}

impl Default for WorkspaceCursorPolicy {
    fn default() -> Self {
        let mut modes = HashMap::new();
        modes.insert(
            "normalized_0_1".into(),
            CoordBounds { min_x: 0.0, max_x: 1.0, min_y: 0.0, max_y: 1.0 },
        );
        modes.insert(
            "viewport_px".into(),
            CoordBounds { min_x: 0.0, max_x: 16384.0, min_y: 0.0, max_y: 16384.0 },
        );
        modes.insert(
            "line_col".into(),
            CoordBounds { min_x: 0.0, max_x: 1_000_000.0, min_y: 0.0, max_y: 1_000_000.0 },
        );
        Self {
            supported_surface_kinds: [
                "board",
                "document",
                "code_editor",
                "browser",
                "terminal",
                "timeline",
                "screen_layer",
                "file_grid",
            ]
            .iter()
            .map(|s| (*s).to_string())
            .collect(),
            allowed_actor_kinds: ["person", "agent", "device"]
                .iter()
                .map(|s| (*s).to_string())
                .collect(),
            coordinate_modes: modes,
            stale_ttl_ms: 15_000.0,
            coalesce_epsilon: 0.0005,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LiveCursorRow {
    pub cursor_id: String,
    pub workspace_id: String,
    pub surface_id: String,
    pub surface_kind: String,
    pub actor_id: String,
    pub actor_kind: String,
    pub made_by: String,
    pub x: f64,
    pub y: f64,
    pub coord_mode: String,
    pub updated_at_ms: f64,
    pub seq: u64,
    pub label: String,
    pub anchor_ref: String,
    pub state: String,
}

pub struct WorkspaceCursorHub {
    pub policy: WorkspaceCursorPolicy,
    pub state_path: Option<PathBuf>,
    seq: u64,
    rows: BTreeMap<(String, String, String), LiveCursorRow>,
    delta_log: VecDeque<Value>,
    max_deltas: usize,
}

impl WorkspaceCursorHub {
    pub fn new(policy: WorkspaceCursorPolicy) -> Self {
        Self {
            policy,
            state_path: None,
            seq: 0,
            rows: BTreeMap::new(),
            delta_log: VecDeque::with_capacity(256),
            max_deltas: 4096,
        }
    }

    pub fn with_state_path(mut self, path: impl AsRef<Path>) -> Self {
        self.state_path = Some(expand_tilde(path));
        self
    }

    pub fn save_state(&self) -> Result<Option<PathBuf>, PerceptionError> {
        let Some(ref p) = self.state_path else {
            return Ok(None);
        };
        if let Some(parent) = p.parent() {
            fs::create_dir_all(parent).map_err(|e| PerceptionError::IoError {
                path: parent.display().to_string(),
                detail: e.to_string(),
            })?;
        }
        let rows_vec: Vec<&LiveCursorRow> = self.rows.values().collect();
        let deltas_vec: Vec<&Value> = self.delta_log.iter().collect();
        let doc = json!({
            "seq": self.seq,
            "rows": rows_vec,
            "delta_log": deltas_vec,
        });
        let pretty = serde_json::to_string_pretty(&doc).map_err(|e| {
            PerceptionError::SerializationError {
                detail: e.to_string(),
            }
        })?;
        let tmp = p.with_extension("json.tmp");
        fs::write(&tmp, pretty).map_err(|e| PerceptionError::IoError {
            path: tmp.display().to_string(),
            detail: e.to_string(),
        })?;
        fs::rename(&tmp, p).map_err(|e| PerceptionError::IoError {
            path: p.display().to_string(),
            detail: e.to_string(),
        })?;
        Ok(Some(p.clone()))
    }

    pub fn load_state(&mut self) -> Result<bool, PerceptionError> {
        let Some(ref p) = self.state_path else {
            return Ok(false);
        };
        if !p.exists() {
            return Ok(false);
        }
        let raw = fs::read_to_string(p).map_err(|e| PerceptionError::IoError {
            path: p.display().to_string(),
            detail: e.to_string(),
        })?;
        let doc: Value = serde_json::from_str(&raw).map_err(|e| {
            PerceptionError::SerializationError {
                detail: e.to_string(),
            }
        })?;
        self.seq = doc.get("seq").and_then(|v| v.as_u64()).unwrap_or(0);
        self.rows.clear();
        if let Some(arr) = doc.get("rows").and_then(|v| v.as_array()) {
            for rv in arr {
                if let Ok(row) = serde_json::from_value::<LiveCursorRow>(rv.clone()) {
                    let key = (
                        row.workspace_id.clone(),
                        row.surface_id.clone(),
                        row.actor_id.clone(),
                    );
                    self.rows.insert(key, row);
                }
            }
        }
        self.delta_log.clear();
        if let Some(arr) = doc.get("delta_log").and_then(|v| v.as_array()) {
            for dv in arr {
                if self.delta_log.len() >= self.max_deltas {
                    self.delta_log.pop_front();
                }
                self.delta_log.push_back(dv.clone());
            }
        }
        Ok(true)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn upsert_cursor(
        &mut self,
        workspace_id: &str,
        surface_id: &str,
        surface_kind: &str,
        actor_id: &str,
        actor_kind: &str,
        x: f64,
        y: f64,
        coord_mode: &str,
        now_ms: f64,
        label: &str,
        anchor_ref: &str,
        state: &str,
        made_by: Option<&str>,
    ) -> Result<(LiveCursorRow, bool), PerceptionError> {
        check_finite(x, "x")?;
        check_finite(y, "y")?;
        check_finite(now_ms, "now_ms")?;
        if !self.policy.supported_surface_kinds.contains(surface_kind) {
            return Err(PerceptionError::CursorSurfaceError {
                code: "unsupported_surface_kind".into(),
                detail: surface_kind.into(),
            });
        }
        if !self.policy.allowed_actor_kinds.contains(actor_kind) {
            return Err(PerceptionError::CursorSurfaceError {
                code: "invalid_actor_kind".into(),
                detail: actor_kind.into(),
            });
        }
        let bounds = self
            .policy
            .coordinate_modes
            .get(coord_mode)
            .ok_or_else(|| PerceptionError::CursorSurfaceError {
                code: "invalid_coordinate_mode".into(),
                detail: coord_mode.into(),
            })?;
        if x < bounds.min_x || x > bounds.max_x || y < bounds.min_y || y > bounds.max_y {
            return Err(PerceptionError::CursorSurfaceError {
                code: "coordinates_out_of_bounds".into(),
                detail: format!("({x}, {y}) outside {coord_mode} bounds"),
            });
        }

        let key = (
            workspace_id.to_string(),
            surface_id.to_string(),
            actor_id.to_string(),
        );
        if let Some(prev) = self.rows.get_mut(&key) {
            if prev.surface_kind == surface_kind
                && prev.coord_mode == coord_mode
                && prev.anchor_ref == anchor_ref
                && prev.state == state
                && (prev.x - x).abs() < self.policy.coalesce_epsilon
                && (prev.y - y).abs() < self.policy.coalesce_epsilon
            {
                prev.updated_at_ms = now_ms;
                return Ok((prev.clone(), false));
            }
        }

        self.seq += 1;
        let row = LiveCursorRow {
            cursor_id: format!("cur:{workspace_id}:{surface_id}:{actor_id}"),
            workspace_id: workspace_id.into(),
            surface_id: surface_id.into(),
            surface_kind: surface_kind.into(),
            actor_id: actor_id.into(),
            actor_kind: actor_kind.into(),
            made_by: made_by.unwrap_or(actor_id).into(),
            x,
            y,
            coord_mode: coord_mode.into(),
            updated_at_ms: now_ms,
            seq: self.seq,
            label: label.into(),
            anchor_ref: anchor_ref.into(),
            state: state.into(),
        };
        self.rows.insert(key, row.clone());
        if self.delta_log.len() >= self.max_deltas {
            self.delta_log.pop_front();
        }
        self.delta_log.push_back(json!({
            "op": "upsert",
            "seq": self.seq,
            "cursor": row,
        }));
        Ok((row, true))
    }

    pub fn prune_stale(&mut self, now_ms: f64) -> Vec<String> {
        let mut removed = Vec::new();
        let ttl = self.policy.stale_ttl_ms;
        let stale_keys: Vec<(String, String, String)> = self
            .rows
            .iter()
            .filter(|(_, r)| (now_ms - r.updated_at_ms) > ttl)
            .map(|(k, _)| k.clone())
            .collect();
        for k in stale_keys {
            if let Some(row) = self.rows.remove(&k) {
                self.seq += 1;
                if self.delta_log.len() >= self.max_deltas {
                    self.delta_log.pop_front();
                }
                self.delta_log.push_back(json!({
                    "op": "remove",
                    "seq": self.seq,
                    "cursor_id": row.cursor_id,
                }));
                removed.push(row.cursor_id);
            }
        }
        removed
    }

    pub fn list_workspace_cursors(
        &mut self,
        workspace_id: &str,
        surface_id: Option<&str>,
        surface_kind: Option<&str>,
        now_ms: Option<f64>,
    ) -> Vec<LiveCursorRow> {
        if let Some(ts) = now_ms {
            self.prune_stale(ts);
        }
        let mut out: Vec<LiveCursorRow> = self
            .rows
            .values()
            .filter(|r| {
                r.workspace_id == workspace_id
                    && surface_id.map(|s| r.surface_id == s).unwrap_or(true)
                    && surface_kind.map(|k| r.surface_kind == k).unwrap_or(true)
            })
            .cloned()
            .collect();
        out.sort_by(|a, b| a.surface_id.cmp(&b.surface_id).then_with(|| a.actor_id.cmp(&b.actor_id)));
        out
    }

    pub fn deltas_since(&self, seq: u64) -> Value {
        let events: Vec<Value> = self
            .delta_log
            .iter()
            .filter(|d| d.get("seq").and_then(|v| v.as_u64()).unwrap_or(0) > seq)
            .cloned()
            .collect();
        json!({
            "head_seq": self.seq,
            "deltas": events,
        })
    }
}
