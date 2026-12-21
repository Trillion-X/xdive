//! Canonical Global Live-Share Invite Link Engine (Track 4A / Gates H1, H3, H4).
//!
//! Pure-Rust, zero extra dependencies, zero closed transport enums (Pattern 81),
//! zero `.unwrap()` in non-test code, zero `CARGO_MANIFEST_DIR` or `/Users/` path leaks.
//!
//! Guarantees:
//! - **Hard loopback refusal (Gate H1):** NEVER mints or returns a `127.0.0.1`, `localhost`,
//!   `::1`, `0.0.0.0`, `::`, IPv4-mapped loopback (`::ffff:127.0.0.1`), or decimal/hex/octal
//!   loopback URL as a remote shareable invite link!
//! - **Honest structured fallback:** When no reachable non-loopback origin is configured
//!   (or a supplied origin is loopback / plaintext public `http://`), returns structured
//!   `status: "remote_relay_not_configured"` with `allow_default_copy_link: false`,
//!   `invite_url: null`, and plain actionable guidance.
//! - **Fragment-only `#t=<token>&k=<e2ee_key>` contract (Gate H4):** Capability tokens and
//!   E2EE root keys ONLY ever appear inside the URL fragment (`#...`), NEVER in query
//!   parameters (`?token=`, `?t=`, `?k=`). Error messages and `redact_invite_url()` never
//!   leak secrets.
//! - **Open-DATA transports (Pattern 81):** All relay/tunnel/meeting-point providers
//!   (`managed_goxdive_rendezvous`, `trillion_meeting_point`, `custom_self_hosted_relay`,
//!   `tailscale_funnel`, `cloudflared_quick_tunnel`, or any synthetic JSON row) are loaded
//!   from `read-data/share-transports.json` (or injected JSON) as string-keyed data structs.

use crate::errors::{SurfaceBridgeError, SurfaceBridgeErrorCode};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::net::{Ipv4Addr, Ipv6Addr};
use std::path::Path;

/// Embedded copy of `read-data/share-transports.json` so library/cdylib consumers
/// work hermetically with zero hardcoded filesystem paths or `CARGO_MANIFEST_DIR` leaks.
const EMBEDDED_SHARE_TRANSPORTS_JSON: &str =
    include_str!("../../../read-data/share-transports.json");

pub const ENV_SHARE_PUBLIC_BASE_URL: &str = "XDIVE_SHARE_PUBLIC_BASE_URL";
pub const STATUS_OK: &str = "ok";
pub const STATUS_REMOTE_RELAY_NOT_CONFIGURED: &str = "remote_relay_not_configured";
pub const STATUS_LAN_ONLY: &str = "lan_only";

// ---------------------------------------------------------------------------
// Open-DATA manifest structs (Pattern 81: ZERO closed transport enums)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct ShareTransportsManifest {
    #[serde(default)]
    pub schema: String,
    #[serde(default)]
    pub probe_policy: serde_json::Value,
    #[serde(default)]
    pub reach_scopes: BTreeMap<String, ReachScopeDefinition>,
    #[serde(default)]
    pub ice_server_profiles: BTreeMap<String, IceServerProfile>,
    #[serde(default)]
    pub routes: Vec<ShareTransportRoute>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct ReachScopeDefinition {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub plain_status: String,
    #[serde(default)]
    pub invited_status: Option<String>,
    #[serde(default)]
    pub allow_default_copy_link: bool,
    #[serde(default)]
    pub primary_action: Option<String>,
    #[serde(default)]
    pub secondary_action: Option<String>,
    #[serde(default)]
    pub secondary_opt_in_action: Option<String>,
    #[serde(default)]
    pub requires_https: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct IceServerProfile {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub stun_urls: Vec<String>,
    #[serde(default)]
    pub turn_urls: Vec<String>,
    #[serde(default)]
    pub turn_urls_env: Option<String>,
    #[serde(default)]
    pub credential_mode: Option<String>,
    #[serde(default)]
    pub credential_ttl_seconds: Option<u64>,
    #[serde(default)]
    pub credential_endpoint: Option<String>,
    #[serde(default)]
    pub secret_env: Option<String>,
    #[serde(default)]
    pub ice_transport_policy: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct ShareTransportRoute {
    #[serde(default)]
    pub id: String,
    #[serde(default = "default_priority")]
    pub priority: i64,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub default_visible: bool,
    #[serde(default)]
    pub user_editable_origin: bool,
    #[serde(default)]
    pub auto_select_only_on_promotion: bool,
    #[serde(default)]
    pub passive_detect_only: bool,
    #[serde(default)]
    pub allow_default_copy_link: Option<bool>,
    #[serde(default)]
    pub reach_scope: String,
    #[serde(default)]
    pub kind: String,
    #[serde(default)]
    pub origin: Option<String>,
    #[serde(default)]
    pub origin_env: Option<String>,
    #[serde(default)]
    pub origin_envs: Vec<String>,
    #[serde(default)]
    pub ice_profile: Option<String>,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub description: String,
}

fn default_priority() -> i64 {
    999
}

fn default_true() -> bool {
    true
}

impl ShareTransportsManifest {
    pub fn embedded_default() -> Result<Self, SurfaceBridgeError> {
        Self::from_json_str(EMBEDDED_SHARE_TRANSPORTS_JSON)
    }

    pub fn from_json_str(raw: &str) -> Result<Self, SurfaceBridgeError> {
        serde_json::from_str(raw).map_err(|e| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::InvalidConfig,
                "INVALID_TRANSPORTS_MANIFEST",
                format!("failed to parse share-transports JSON: {e}"),
            )
        })
    }

    pub fn from_path(path: &Path) -> Result<Self, SurfaceBridgeError> {
        let raw = std::fs::read_to_string(path).map_err(|e| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::InvalidConfig,
                "TRANSPORTS_MANIFEST_READ_FAILED",
                format!("failed to read share-transports file: {e}"),
            )
        })?;
        Self::from_json_str(&raw)
    }

    /// Return enabled non-promotion-only routes ordered by ascending numeric `priority`.
    pub fn ordered_routes(&self, preferred_route_id: Option<&str>) -> Vec<&ShareTransportRoute> {
        let mut routes: Vec<&ShareTransportRoute> = self
            .routes
            .iter()
            .filter(|r| !r.id.is_empty() && r.enabled && !r.auto_select_only_on_promotion)
            .collect();
        routes.sort_by_key(|r| {
            let boosted = preferred_route_id
                .map(|pref| if r.id == pref { 0 } else { 1 })
                .unwrap_or(1);
            (boosted, r.priority)
        });
        routes
    }

    pub fn scope_meta(&self, scope_id: &str) -> ReachScopeDefinition {
        if let Some(found) = self.reach_scopes.get(scope_id) {
            return found.clone();
        }
        if let Some(lb) = self.reach_scopes.get("loopback") {
            return lb.clone();
        }
        ReachScopeDefinition {
            id: scope_id.to_string(),
            label: "This Mac only".to_string(),
            plain_status: "This Mac only — connect internet relay to share remotely".to_string(),
            invited_status: None,
            allow_default_copy_link: false,
            primary_action: Some("Retry internet connection".to_string()),
            secondary_action: None,
            secondary_opt_in_action: Some("Copy local-only link (this Mac only)".to_string()),
            requires_https: false,
        }
    }
}

// ---------------------------------------------------------------------------
// Fail-closed origin reach-scope classifier (parity with reachability_ladder.mjs)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OriginClassification {
    /// Open string scope: `"global"`, `"lan"`, `"loopback"`, `"insecure_public_http"`, or `"invalid"`.
    pub reach_scope: String,
    pub allowed_for_remote: bool,
    pub allow_default_copy_link: bool,
    pub normalized_origin: Option<String>,
    pub hostname: Option<String>,
    pub protocol: Option<String>,
    pub reason: String,
}

fn invalid_origin(
    protocol: Option<String>,
    hostname: Option<String>,
    reason: &str,
) -> OriginClassification {
    OriginClassification {
        reach_scope: "invalid".to_string(),
        allowed_for_remote: false,
        allow_default_copy_link: false,
        normalized_origin: None,
        hostname,
        protocol,
        reason: reason.to_string(),
    }
}

fn split_authority_host_port(authority: &str) -> Option<(String, Option<u16>)> {
    if authority.is_empty() {
        return None;
    }
    // Strip optional userinfo (`user:pass@host`) — inspect the host after the last `@`.
    let host_port = match authority.rfind('@') {
        Some(idx) => &authority[idx + 1..],
        None => authority,
    };
    if host_port.is_empty() {
        return None;
    }
    if let Some(rest) = host_port.strip_prefix('[') {
        let close = rest.find(']')?;
        let host = &rest[..close];
        let after = &rest[close + 1..];
        let port = if after.is_empty() {
            None
        } else if let Some(p_str) = after.strip_prefix(':') {
            if p_str.is_empty() {
                None
            } else {
                Some(p_str.parse::<u16>().ok()?)
            }
        } else {
            return None;
        };
        if host.is_empty() {
            return None;
        }
        return Some((host.to_string(), port));
    }
    if let Some(colon) = host_port.rfind(':') {
        // Ensure there's only one colon (unbracketed IPv6 in authority is invalid)
        if host_port[..colon].contains(':') {
            return None;
        }
        let host = &host_port[..colon];
        let p_str = &host_port[colon + 1..];
        if host.is_empty() {
            return None;
        }
        let port = if p_str.is_empty() {
            None
        } else {
            Some(p_str.parse::<u16>().ok()?)
        };
        return Some((host.to_string(), port));
    }
    Some((host_port.to_string(), None))
}

fn parse_ipv4_component(part: &str) -> Option<u32> {
    if part.is_empty() {
        return None;
    }
    if let Some(hex) = part.strip_prefix("0x").or_else(|| part.strip_prefix("0X")) {
        if hex.is_empty() || !hex.chars().all(|c| c.is_ascii_hexdigit()) {
            return None;
        }
        return u32::from_str_radix(hex, 16).ok();
    }
    if part.len() > 1 && part.starts_with('0') && part.chars().all(|c| ('0'..='7').contains(&c)) {
        return u32::from_str_radix(&part[1..], 8).ok();
    }
    if part.chars().all(|c| c.is_ascii_digit()) {
        return part.parse::<u32>().ok();
    }
    None
}

/// Parse standard dotted-quad AND shorthand decimal/hex/octal IPv4 forms
/// (e.g. `2130706433`, `0x7f000001`, `0177.0.0.1`, `127.1`) so loopback bypasses fail closed.
fn parse_ipv4_flexible(host: &str) -> Option<Ipv4Addr> {
    if let Ok(ip) = host.parse::<Ipv4Addr>() {
        return Some(ip);
    }
    let parts: Vec<&str> = host.split('.').collect();
    if parts.is_empty() || parts.len() > 4 {
        return None;
    }
    let mut vals = Vec::with_capacity(parts.len());
    for p in &parts {
        vals.push(parse_ipv4_component(p)?);
    }
    let addr_u32 = match vals.as_slice() {
        [a] => *a,
        [a, b] if *a <= 0xff && *b <= 0x00ff_ffff => (a << 24) | b,
        [a, b, c] if *a <= 0xff && *b <= 0xff && *c <= 0xffff => (a << 24) | (b << 16) | c,
        [a, b, c, d] if *a <= 0xff && *b <= 0xff && *c <= 0xff && *d <= 0xff => {
            (a << 24) | (b << 16) | (c << 8) | d
        }
        _ => return None,
    };
    Some(Ipv4Addr::from(addr_u32))
}

fn classify_ipv4_addr(ip: Ipv4Addr) -> &'static str {
    let [a, b, _, _] = ip.octets();
    // 127.0.0.0/8 (loopback) and 0.0.0.0/8 (unspecified / "this host")
    if a == 127 || a == 0 {
        return "loopback";
    }
    // RFC1918
    if a == 10 || (a == 172 && (16..=31).contains(&b)) || (a == 192 && b == 168) {
        return "lan";
    }
    // Link-local 169.254.0.0/16
    if a == 169 && b == 254 {
        return "lan";
    }
    // CGNAT / Tailscale RFC6598 100.64.0.0/10
    if a == 100 && (64..=127).contains(&b) {
        return "lan";
    }
    "public"
}

fn classify_ipv6_addr(ip: Ipv6Addr) -> &'static str {
    if let Some(mapped) = ip.to_ipv4_mapped() {
        return classify_ipv4_addr(mapped);
    }
    if ip.is_loopback() || ip.is_unspecified() {
        return "loopback";
    }
    let segs = ip.segments();
    // ULA fc00::/7
    if (segs[0] & 0xfe00) == 0xfc00 {
        return "lan";
    }
    // Link-local fe80::/10
    if (segs[0] & 0xffc0) == 0xfe80 {
        return "lan";
    }
    "public"
}

fn format_normalized_origin(scheme: &str, canonical_host: &str, is_ipv6: bool, port: Option<u16>) -> String {
    let default_port = if scheme == "https" { 443 } else { 80 };
    let host_part = if is_ipv6 {
        format!("[{canonical_host}]")
    } else {
        canonical_host.to_string()
    };
    match port {
        Some(p) if p != default_port => format!("{scheme}://{host_part}:{p}"),
        _ => format!("{scheme}://{host_part}"),
    }
}

/// Fail-closed origin reach-scope classifier (parity with `reachability_ladder.mjs#classifyOriginReachScope`).
pub fn classify_origin_reach_scope(input_url: &str) -> OriginClassification {
    let trimmed = input_url.trim();
    if trimmed.is_empty() {
        return invalid_origin(None, None, "EMPTY_ORIGIN_URL");
    }
    if trimmed.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return invalid_origin(None, None, "MALFORMED_ORIGIN_URL");
    }

    let Some(scheme_sep) = trimmed.find("://") else {
        return invalid_origin(None, None, "MALFORMED_ORIGIN_URL");
    };
    let scheme = trimmed[..scheme_sep].to_ascii_lowercase();
    let protocol = format!("{scheme}:");
    if scheme != "http" && scheme != "https" {
        return invalid_origin(Some(protocol), None, "UNSUPPORTED_PROTOCOL");
    }
    let rest = &trimmed[scheme_sep + 3..];
    let authority_end = rest
        .find(|c| matches!(c, '/' | '?' | '#'))
        .unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    let Some((raw_host, port)) = split_authority_host_port(authority) else {
        return invalid_origin(Some(protocol), None, "MALFORMED_ORIGIN_URL");
    };

    // Normalize hostname: lowercase, strip IPv6 zone id (`%en0`), strip trailing dots.
    let lower = raw_host.to_ascii_lowercase();
    let no_zone = lower.split('%').next().unwrap_or(&lower);
    let clean_host = no_zone.trim_end_matches('.');
    if clean_host.is_empty() {
        return invalid_origin(Some(protocol), None, "MALFORMED_ORIGIN_URL");
    }

    // Reject explicit loopback hostnames first (Gate H1 hard refusal)
    if clean_host == "localhost"
        || clean_host.ends_with(".localhost")
        || clean_host == "0.0.0.0"
        || clean_host == "::"
        || clean_host == "::1"
    {
        let is_v6 = clean_host.contains(':');
        return OriginClassification {
            reach_scope: "loopback".to_string(),
            allowed_for_remote: false,
            allow_default_copy_link: false,
            normalized_origin: Some(format_normalized_origin(&scheme, clean_host, is_v6, port)),
            hostname: Some(clean_host.to_string()),
            protocol: Some(protocol),
            reason: "LOOPBACK_REFUSED_FOR_REMOTE".to_string(),
        };
    }

    // IPv4 literal (including decimal/hex/octal obfuscation)
    if let Some(ip4) = parse_ipv4_flexible(clean_host) {
        let canonical = ip4.to_string();
        let origin = format_normalized_origin(&scheme, &canonical, false, port);
        return match classify_ipv4_addr(ip4) {
            "loopback" => OriginClassification {
                reach_scope: "loopback".to_string(),
                allowed_for_remote: false,
                allow_default_copy_link: false,
                normalized_origin: Some(origin),
                hostname: Some(canonical),
                protocol: Some(protocol),
                reason: "LOOPBACK_REFUSED_FOR_REMOTE".to_string(),
            },
            "lan" => OriginClassification {
                reach_scope: "lan".to_string(),
                allowed_for_remote: false,
                allow_default_copy_link: true,
                normalized_origin: Some(origin),
                hostname: Some(canonical),
                protocol: Some(protocol),
                reason: "LAN_ONLY_ORIGIN".to_string(),
            },
            _ if scheme != "https" => OriginClassification {
                reach_scope: "insecure_public_http".to_string(),
                allowed_for_remote: false,
                allow_default_copy_link: false,
                normalized_origin: Some(origin),
                hostname: Some(canonical),
                protocol: Some(protocol),
                reason: "PUBLIC_HTTP_TLS_REQUIRED".to_string(),
            },
            _ => OriginClassification {
                reach_scope: "global".to_string(),
                allowed_for_remote: true,
                allow_default_copy_link: true,
                normalized_origin: Some(origin),
                hostname: Some(canonical),
                protocol: Some(protocol),
                reason: "PUBLIC_HTTPS_ORIGIN".to_string(),
            },
        };
    }

    // IPv6 literal
    if clean_host.contains(':') {
        let Ok(ip6) = clean_host.parse::<Ipv6Addr>() else {
            return invalid_origin(Some(protocol), Some(clean_host.to_string()), "INVALID_IPV6_HOST");
        };
        let canonical = ip6.to_string();
        let origin = format_normalized_origin(&scheme, &canonical, true, port);
        return match classify_ipv6_addr(ip6) {
            "loopback" => OriginClassification {
                reach_scope: "loopback".to_string(),
                allowed_for_remote: false,
                allow_default_copy_link: false,
                normalized_origin: Some(origin),
                hostname: Some(canonical),
                protocol: Some(protocol),
                reason: "LOOPBACK_REFUSED_FOR_REMOTE".to_string(),
            },
            "lan" => OriginClassification {
                reach_scope: "lan".to_string(),
                allowed_for_remote: false,
                allow_default_copy_link: true,
                normalized_origin: Some(origin),
                hostname: Some(canonical),
                protocol: Some(protocol),
                reason: "LAN_ONLY_ORIGIN".to_string(),
            },
            _ if scheme != "https" => OriginClassification {
                reach_scope: "insecure_public_http".to_string(),
                allowed_for_remote: false,
                allow_default_copy_link: false,
                normalized_origin: Some(origin),
                hostname: Some(canonical),
                protocol: Some(protocol),
                reason: "PUBLIC_HTTP_TLS_REQUIRED".to_string(),
            },
            _ => OriginClassification {
                reach_scope: "global".to_string(),
                allowed_for_remote: true,
                allow_default_copy_link: true,
                normalized_origin: Some(origin),
                hostname: Some(canonical),
                protocol: Some(protocol),
                reason: "PUBLIC_HTTPS_ORIGIN".to_string(),
            },
        };
    }

    // Reject obviously invalid DNS characters
    if !clean_host
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '.')
        || clean_host.starts_with('.')
        || clean_host.contains("..")
    {
        return invalid_origin(Some(protocol), Some(clean_host.to_string()), "MALFORMED_HOSTNAME");
    }

    let origin = format_normalized_origin(&scheme, clean_host, false, port);

    // Local / mDNS / single-label hostnames -> LAN only
    if clean_host.ends_with(".local")
        || clean_host.ends_with(".lan")
        || clean_host.ends_with(".internal")
        || clean_host.ends_with(".home.arpa")
        || !clean_host.contains('.')
    {
        return OriginClassification {
            reach_scope: "lan".to_string(),
            allowed_for_remote: false,
            allow_default_copy_link: true,
            normalized_origin: Some(origin),
            hostname: Some(clean_host.to_string()),
            protocol: Some(protocol),
            reason: "LAN_LOCAL_HOSTNAME".to_string(),
        };
    }

    // Public DNS hostnames MUST use https://
    if scheme != "https" {
        return OriginClassification {
            reach_scope: "insecure_public_http".to_string(),
            allowed_for_remote: false,
            allow_default_copy_link: false,
            normalized_origin: Some(origin),
            hostname: Some(clean_host.to_string()),
            protocol: Some(protocol),
            reason: "PUBLIC_HTTP_TLS_REQUIRED".to_string(),
        };
    }

    OriginClassification {
        reach_scope: "global".to_string(),
        allowed_for_remote: true,
        allow_default_copy_link: true,
        normalized_origin: Some(origin),
        hostname: Some(clean_host.to_string()),
        protocol: Some(protocol),
        reason: "PUBLIC_HTTPS_ORIGIN".to_string(),
    }
}

// ---------------------------------------------------------------------------
// Open-DATA remote origin resolution + honest `remote_relay_not_configured`
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RejectedOriginCandidate {
    pub route_id: String,
    pub origin: Option<String>,
    pub reach_scope: String,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RemoteOriginResolution {
    pub ok: bool,
    pub status: String,
    pub route_id: Option<String>,
    pub route_label: Option<String>,
    pub route_kind: Option<String>,
    pub origin: Option<String>,
    pub reach_scope: String,
    pub allowed_for_remote: bool,
    pub allow_default_copy_link: bool,
    pub plain_status: String,
    pub guidance: Option<String>,
    pub rejected_candidates: Vec<RejectedOriginCandidate>,
}

pub fn remote_relay_guidance() -> String {
    format!(
        "Configure {ENV_SHARE_PUBLIC_BASE_URL} (or an HTTPS route in read-data/share-transports.json, such as https://join.goxdive.com, a self-hosted relay, Tailscale Funnel, or Cloudflare Tunnel) to mint remote invite links."
    )
}

fn non_empty_env<'a, F>(env_get: &F, key: &str) -> Option<String>
where
    F: Fn(&str) -> Option<String>,
{
    env_get(key)
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

fn resolve_route_origin<F>(
    route: &ShareTransportRoute,
    custom_origin: Option<&str>,
    env_get: &F,
) -> Option<String>
where
    F: Fn(&str) -> Option<String>,
{
    if route.user_editable_origin {
        if let Some(c) = custom_origin.map(str::trim).filter(|s| !s.is_empty()) {
            return Some(c.to_string());
        }
    }
    for key in &route.origin_envs {
        if let Some(v) = non_empty_env(env_get, key) {
            return Some(v);
        }
    }
    if let Some(ref key) = route.origin_env {
        if let Some(v) = non_empty_env(env_get, key) {
            return Some(v);
        }
    }
    route
        .origin
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

/// Resolve a remote-reachable HTTPS origin purely from explicit override, env vars,
/// and open-DATA `share-transports.json` routes (ZERO closed transport enums!).
///
/// Any loopback (`127.0.0.1`, `localhost`, `::1`, `0.0.0.0`) or plaintext public `http://`
/// candidate is recorded in `rejected_candidates` and REFUSED fail-closed.
/// When no global HTTPS origin is available, returns honest `status: "remote_relay_not_configured"`.
pub fn resolve_remote_origin<F>(
    manifest: &ShareTransportsManifest,
    env_get: F,
    explicit_origin: Option<&str>,
    custom_origin: Option<&str>,
    preferred_route_id: Option<&str>,
) -> RemoteOriginResolution
where
    F: Fn(&str) -> Option<String>,
{
    let mut rejected = Vec::new();

    // 1. If caller explicitly passed an origin (e.g. from RPC or test), classify strictly.
    //    If it's loopback/insecure/invalid, DO NOT silently accept or substitute a different host.
    if let Some(raw) = explicit_origin.map(str::trim).filter(|s| !s.is_empty()) {
        let cls = classify_origin_reach_scope(raw);
        if cls.reach_scope == "global" {
            let scope_meta = manifest.scope_meta("global");
            return RemoteOriginResolution {
                ok: true,
                status: STATUS_OK.to_string(),
                route_id: preferred_route_id
                    .map(str::to_string)
                    .or_else(|| Some("explicit_origin".to_string())),
                route_label: Some("Configured HTTPS relay".to_string()),
                route_kind: Some("https_rendezvous".to_string()),
                origin: cls.normalized_origin,
                reach_scope: "global".to_string(),
                allowed_for_remote: true,
                allow_default_copy_link: scope_meta.allow_default_copy_link,
                plain_status: scope_meta.plain_status,
                guidance: None,
                rejected_candidates: rejected,
            };
        }
        rejected.push(RejectedOriginCandidate {
            route_id: "explicit_origin".to_string(),
            origin: cls.normalized_origin.clone(),
            reach_scope: cls.reach_scope.clone(),
            reason: cls.reason.clone(),
        });
        let scope_meta = manifest.scope_meta(&cls.reach_scope);
        let guidance = if cls.reach_scope == "insecure_public_http" {
            format!(
                "Remote sharing requires HTTPS for end-to-end encryption (plaintext HTTP was refused). {}",
                remote_relay_guidance()
            )
        } else {
            remote_relay_guidance()
        };
        return RemoteOriginResolution {
            ok: false,
            status: STATUS_REMOTE_RELAY_NOT_CONFIGURED.to_string(),
            route_id: None,
            route_label: None,
            route_kind: None,
            origin: None,
            reach_scope: if cls.reach_scope == "invalid" {
                "loopback".to_string()
            } else {
                cls.reach_scope
            },
            allowed_for_remote: false,
            allow_default_copy_link: false,
            plain_status: scope_meta.plain_status,
            guidance: Some(guidance),
            rejected_candidates: rejected,
        };
    }

    // 2. Check global env override XDIVE_SHARE_PUBLIC_BASE_URL (must be non-loopback HTTPS)
    if let Some(env_origin) = non_empty_env(&env_get, ENV_SHARE_PUBLIC_BASE_URL) {
        let cls = classify_origin_reach_scope(&env_origin);
        if cls.reach_scope == "global" {
            let scope_meta = manifest.scope_meta("global");
            return RemoteOriginResolution {
                ok: true,
                status: STATUS_OK.to_string(),
                route_id: preferred_route_id
                    .map(str::to_string)
                    .or_else(|| Some("env_share_public_base_url".to_string())),
                route_label: Some("Configured public relay".to_string()),
                route_kind: Some("https_rendezvous".to_string()),
                origin: cls.normalized_origin,
                reach_scope: "global".to_string(),
                allowed_for_remote: true,
                allow_default_copy_link: scope_meta.allow_default_copy_link,
                plain_status: scope_meta.plain_status,
                guidance: None,
                rejected_candidates: rejected,
            };
        }
        rejected.push(RejectedOriginCandidate {
            route_id: ENV_SHARE_PUBLIC_BASE_URL.to_string(),
            origin: cls.normalized_origin,
            reach_scope: cls.reach_scope,
            reason: cls.reason,
        });
    }

    // 3. Walk open-DATA routes in ascending priority order
    for route in manifest.ordered_routes(preferred_route_id) {
        let Some(raw_origin) = resolve_route_origin(route, custom_origin, &env_get) else {
            continue;
        };
        let cls = classify_origin_reach_scope(&raw_origin);
        if cls.reach_scope == "global" {
            let scope_meta = manifest.scope_meta("global");
            let allow_copy = route.allow_default_copy_link.unwrap_or(scope_meta.allow_default_copy_link);
            return RemoteOriginResolution {
                ok: true,
                status: STATUS_OK.to_string(),
                route_id: Some(route.id.clone()),
                route_label: Some(if route.label.is_empty() {
                    route.id.clone()
                } else {
                    route.label.clone()
                }),
                route_kind: Some(route.kind.clone()),
                origin: cls.normalized_origin,
                reach_scope: "global".to_string(),
                allowed_for_remote: true,
                allow_default_copy_link: allow_copy,
                plain_status: scope_meta.plain_status,
                guidance: None,
                rejected_candidates: rejected,
            };
        }
        rejected.push(RejectedOriginCandidate {
            route_id: route.id.clone(),
            origin: cls.normalized_origin,
            reach_scope: cls.reach_scope,
            reason: cls.reason,
        });
    }

    // 4. Honest fallback: NO global HTTPS origin configured or all rejected
    let loopback_meta = manifest.scope_meta("loopback");
    RemoteOriginResolution {
        ok: false,
        status: STATUS_REMOTE_RELAY_NOT_CONFIGURED.to_string(),
        route_id: None,
        route_label: None,
        route_kind: None,
        origin: None,
        reach_scope: "loopback".to_string(),
        allowed_for_remote: false,
        allow_default_copy_link: false,
        plain_status: loopback_meta.plain_status,
        guidance: Some(remote_relay_guidance()),
        rejected_candidates: rejected,
    }
}

// ---------------------------------------------------------------------------
// Percent-encoding & Fragment-Only `#t=<token>&k=<e2ee_key>` Invite URLs
// ---------------------------------------------------------------------------

/// RFC 3986 unreserved percent-encoding (safe for path segments and fragment values).
fn percent_encode_component(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for &b in raw.as_bytes() {
        let is_unreserved =
            b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~');
        if is_unreserved {
            out.push(b as char);
        } else {
            out.push('%');
            let hi = b >> 4;
            let lo = b & 0x0f;
            out.push(char::from(if hi < 10 { b'0' + hi } else { b'A' + (hi - 10) }));
            out.push(char::from(if lo < 10 { b'0' + lo } else { b'A' + (lo - 10) }));
        }
    }
    out
}

fn percent_decode_component(raw: &str) -> Result<String, SurfaceBridgeError> {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'%' if i + 2 < bytes.len() => {
                let hi = (bytes[i + 1] as char).to_digit(16);
                let lo = (bytes[i + 2] as char).to_digit(16);
                if let (Some(h), Some(l)) = (hi, lo) {
                    out.push(((h << 4) | l) as u8);
                    i += 3;
                } else {
                    return Err(SurfaceBridgeError::new(
                        SurfaceBridgeErrorCode::InvalidInviteUrl,
                        "INVALID_INVITE_URL",
                        "malformed percent-encoding in invite URL",
                    ));
                }
            }
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            b => {
                out.push(b);
                i += 1;
            }
        }
    }
    String::from_utf8(out).map_err(|_| {
        SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::InvalidInviteUrl,
            "INVALID_INVITE_URL",
            "invite URL component is not valid UTF-8",
        )
    })
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InviteLinkRequest {
    pub room_id: String,
    pub token: String,
    #[serde(default)]
    pub e2ee_key: Option<String>,
    #[serde(default)]
    pub mode: Option<String>,
    /// Explicit signaling origin override (still subject to hard loopback refusal!).
    #[serde(default)]
    pub origin: Option<String>,
    /// Optional custom self-hosted HTTPS relay origin for `user_editable_origin` routes.
    #[serde(default)]
    pub custom_origin: Option<String>,
    #[serde(default)]
    pub preferred_route_id: Option<String>,
    /// If true, refuses minting an invite URL without an E2EE key (`#k=`).
    #[serde(default)]
    pub require_e2ee_key: bool,
    /// Explicitly opt in ONLY for local diagnostic loopback URLs (default `false` — hard refusal!).
    #[serde(default)]
    pub allow_loopback_local_only: bool,
    /// Optional injected manifest JSON (zero hardcoded disk paths).
    #[serde(default)]
    pub transports: Option<ShareTransportsManifest>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InviteLinkResponse {
    pub ok: bool,
    pub status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error_code: Option<String>,
    pub invite_url: Option<String>,
    pub redacted_url: Option<String>,
    pub origin: Option<String>,
    pub route_id: Option<String>,
    pub reach_scope: String,
    pub allowed_for_remote: bool,
    pub allow_default_copy_link: bool,
    pub token_in_fragment_only: bool,
    pub has_e2ee_key: bool,
    pub plain_status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub guidance: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub rejected_candidates: Vec<RejectedOriginCandidate>,
}

/// Build a canonical remote invite URL using fragment-only `#t=<token>&k=<e2ee_key>`.
///
/// Guarantees:
/// - **Hard loopback refusal:** Returns `ok: false, status: "remote_relay_not_configured", invite_url: null`
///   if the resolved origin is loopback (`127.0.0.1`, `localhost`, `::1`, `0.0.0.0`, etc.),
///   plaintext public `http://`, or unconfigured.
/// - **Fragment-only secrets:** `?` query string is ALWAYS empty; `#t=` (and optional `#k=`, `#m=`)
///   live exclusively in the URL fragment.
/// - **Zero secret echo:** Errors and `redacted_url` never expose `token` or `e2ee_key`.
pub fn build_remote_invite_url<F>(
    req: &InviteLinkRequest,
    env_get: F,
) -> Result<InviteLinkResponse, SurfaceBridgeError>
where
    F: Fn(&str) -> Option<String>,
{
    let room_id = req.room_id.trim();
    if room_id.is_empty() || room_id.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::MissingField,
            "MISSING_ROOM_ID",
            "room_id must be a non-empty string without whitespace",
        ));
    }
    let token = req.token.trim();
    if token.is_empty() || token.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::MissingField,
            "MISSING_TOKEN",
            "token must be a non-empty string without whitespace",
        ));
    }
    let e2ee_key = match req.e2ee_key.as_deref() {
        Some(k) => {
            let trimmed = k.trim();
            if trimmed.is_empty() {
                None
            } else if trimmed.chars().any(|c| c.is_control() || c.is_whitespace()) {
                return Err(SurfaceBridgeError::new(
                    SurfaceBridgeErrorCode::InvalidInviteUrl,
                    "INVALID_E2EE_KEY",
                    "e2ee_key must not contain whitespace or control characters",
                ));
            } else {
                Some(trimmed)
            }
        }
        None => None,
    };
    if req.require_e2ee_key && e2ee_key.is_none() {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::MissingField,
            "MISSING_E2EE_KEY",
            "e2ee_key is required for end-to-end encrypted invite links",
        ));
    }

    let manifest = match &req.transports {
        Some(m) => m.clone(),
        None => ShareTransportsManifest::embedded_default()?,
    };

    let resolution = resolve_remote_origin(
        &manifest,
        env_get,
        req.origin.as_deref(),
        req.custom_origin.as_deref(),
        req.preferred_route_id.as_deref(),
    );

    if !resolution.ok {
        // Explicit opt-in for local-only diagnostics ONLY (never default!)
        if req.allow_loopback_local_only {
            if let Some(raw_origin) = req.origin.as_deref().map(str::trim).filter(|s| !s.is_empty())
            {
                let cls = classify_origin_reach_scope(raw_origin);
                if cls.reach_scope == "loopback" || cls.reach_scope == "lan" {
                    if let Some(base) = cls.normalized_origin {
                        let url = format_fragment_invite_url(
                            &base,
                            room_id,
                            token,
                            e2ee_key,
                            req.mode.as_deref(),
                        );
                        let redacted = redact_invite_url(&url);
                        let meta = manifest.scope_meta(&cls.reach_scope);
                        return Ok(InviteLinkResponse {
                            ok: true,
                            status: if cls.reach_scope == "lan" {
                                STATUS_LAN_ONLY.to_string()
                            } else {
                                "local_only".to_string()
                            },
                            error_code: None,
                            invite_url: Some(url),
                            redacted_url: Some(redacted),
                            origin: Some(base),
                            route_id: Some("local_only_opt_in".to_string()),
                            reach_scope: cls.reach_scope.clone(),
                            allowed_for_remote: false,
                            allow_default_copy_link: cls.reach_scope == "lan",
                            token_in_fragment_only: true,
                            has_e2ee_key: e2ee_key.is_some(),
                            plain_status: meta.plain_status,
                            guidance: Some(remote_relay_guidance()),
                            rejected_candidates: resolution.rejected_candidates,
                        });
                    }
                }
            }
        }

        let err_code = resolution
            .rejected_candidates
            .first()
            .map(|c| c.reason.clone())
            .unwrap_or_else(|| "REMOTE_RELAY_NOT_CONFIGURED".to_string());
        return Ok(InviteLinkResponse {
            ok: false,
            status: STATUS_REMOTE_RELAY_NOT_CONFIGURED.to_string(),
            error_code: Some(err_code),
            invite_url: None,
            redacted_url: None,
            origin: None,
            route_id: None,
            reach_scope: resolution.reach_scope,
            allowed_for_remote: false,
            allow_default_copy_link: false,
            token_in_fragment_only: true,
            has_e2ee_key: e2ee_key.is_some(),
            plain_status: resolution.plain_status,
            guidance: resolution.guidance,
            rejected_candidates: resolution.rejected_candidates,
        });
    }

    let Some(base_origin) = resolution.origin else {
        let meta = manifest.scope_meta("loopback");
        return Ok(InviteLinkResponse {
            ok: false,
            status: STATUS_REMOTE_RELAY_NOT_CONFIGURED.to_string(),
            error_code: Some("REMOTE_RELAY_NOT_CONFIGURED".to_string()),
            invite_url: None,
            redacted_url: None,
            origin: None,
            route_id: None,
            reach_scope: "loopback".to_string(),
            allowed_for_remote: false,
            allow_default_copy_link: false,
            token_in_fragment_only: true,
            has_e2ee_key: e2ee_key.is_some(),
            plain_status: meta.plain_status,
            guidance: Some(remote_relay_guidance()),
            rejected_candidates: resolution.rejected_candidates,
        });
    };

    let url = format_fragment_invite_url(&base_origin, room_id, token, e2ee_key, req.mode.as_deref());
    let redacted = redact_invite_url(&url);

    Ok(InviteLinkResponse {
        ok: true,
        status: STATUS_OK.to_string(),
        error_code: None,
        invite_url: Some(url),
        redacted_url: Some(redacted),
        origin: Some(base_origin),
        route_id: resolution.route_id,
        reach_scope: resolution.reach_scope,
        allowed_for_remote: true,
        allow_default_copy_link: resolution.allow_default_copy_link,
        token_in_fragment_only: true,
        has_e2ee_key: e2ee_key.is_some(),
        plain_status: resolution.plain_status,
        guidance: None,
        rejected_candidates: resolution.rejected_candidates,
    })
}

fn format_fragment_invite_url(
    base_origin: &str,
    room_id: &str,
    token: &str,
    e2ee_key: Option<&str>,
    mode: Option<&str>,
) -> String {
    let base = base_origin.trim_end_matches('/');
    let encoded_room = percent_encode_component(room_id);
    let mut frag_parts = Vec::with_capacity(3);
    frag_parts.push(format!("t={}", percent_encode_component(token)));
    if let Some(k) = e2ee_key {
        frag_parts.push(format!("k={}", percent_encode_component(k)));
    }
    if let Some(m) = mode.map(str::trim).filter(|s| !s.is_empty() && *s != "viewer") {
        frag_parts.push(format!("m={}", percent_encode_component(m)));
    }
    format!("{base}/r/{encoded_room}#{}", frag_parts.join("&"))
}

/// Strip `#...` fragment (and redact any accidental query parameter values) for safe logging.
pub fn redact_invite_url(url: &str) -> String {
    let no_frag = match url.find('#') {
        Some(idx) => &url[..idx],
        None => url,
    };
    match no_frag.find('?') {
        Some(idx) => format!("{}?[redacted]", &no_frag[..idx]),
        None => no_frag.to_string(),
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ValidatedInviteUrl {
    pub origin: String,
    pub room_id: String,
    pub reach_scope: String,
    pub allowed_for_remote: bool,
    pub has_token: bool,
    pub has_e2ee_key: bool,
    pub mode: String,
    pub redacted_url: String,
}

/// Validate that an invite URL is safe for remote sharing:
/// - Rejects any `?token=`, `?t=`, `?k=`, `?e2ee_key=` query parameters (`TOKEN_QUERY_FORBIDDEN`).
/// - Rejects loopback origins (`LOOPBACK_REFUSED_FOR_REMOTE`).
/// - Rejects plaintext public `http://` (`PUBLIC_HTTP_TLS_REQUIRED`).
/// - Verifies `/r/<room_id>` path and `#t=<token>` fragment presence.
/// - Never echoes raw token or E2EE key in output or error messages.
pub fn validate_invite_url(url: &str, require_remote: bool) -> Result<ValidatedInviteUrl, SurfaceBridgeError> {
    let trimmed = url.trim();
    if trimmed.is_empty() || trimmed.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::InvalidInviteUrl,
            "INVALID_INVITE_URL",
            "invite URL must be non-empty and free of whitespace",
        ));
    }

    let (before_frag, frag_opt) = match trimmed.find('#') {
        Some(idx) => (&trimmed[..idx], Some(&trimmed[idx + 1..])),
        None => (trimmed, None),
    };
    let (base_and_path, query_opt) = match before_frag.find('?') {
        Some(idx) => (&before_frag[..idx], Some(&before_frag[idx + 1..])),
        None => (before_frag, None),
    };

    // Gate H4: forbid secrets in query string!
    if let Some(q) = query_opt {
        for pair in q.split('&') {
            let key = pair.split('=').next().unwrap_or("").trim().to_ascii_lowercase();
            if matches!(key.as_str(), "token" | "t" | "k" | "e2ee_key" | "key") {
                return Err(SurfaceBridgeError::new(
                    SurfaceBridgeErrorCode::TokenQueryForbidden,
                    "TOKEN_QUERY_FORBIDDEN",
                    "capability tokens and E2EE keys must live in the URL #fragment, never in query parameters",
                ));
            }
        }
    }

    let cls = classify_origin_reach_scope(base_and_path);
    if cls.reach_scope == "invalid" {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::InvalidInviteUrl,
            "INVALID_INVITE_URL",
            format!("invalid invite URL origin: {}", cls.reason),
        ));
    }
    if require_remote {
        if cls.reach_scope == "loopback" {
            return Err(SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::LoopbackRefusedForRemote,
                "LOOPBACK_REFUSED_FOR_REMOTE",
                "loopback address (127.0.0.1 / localhost / ::1) cannot be used as a remote invite URL",
            ));
        }
        if cls.reach_scope == "insecure_public_http" {
            return Err(SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::PublicHttpTlsRequired,
                "PUBLIC_HTTP_TLS_REQUIRED",
                "remote invite URL must use https://",
            ));
        }
        if cls.reach_scope != "global" {
            return Err(SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::RemoteRelayNotConfigured,
                "REMOTE_RELAY_NOT_CONFIGURED",
                "invite URL origin is not globally reachable",
            ));
        }
    }

    let origin = cls.normalized_origin.ok_or_else(|| {
        SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::InvalidInviteUrl,
            "INVALID_INVITE_URL",
            "missing normalized origin",
        )
    })?;

    // Extract `/r/<room_id>`
    let Some(scheme_sep) = base_and_path.find("://") else {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::InvalidInviteUrl,
            "INVALID_INVITE_URL",
            "invite URL missing scheme",
        ));
    };
    let after_scheme = &base_and_path[scheme_sep + 3..];
    let path = after_scheme
        .find('/')
        .map(|i| &after_scheme[i..])
        .unwrap_or("/");
    let Some(room_seg) = path.strip_prefix("/r/") else {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::InvalidInviteUrl,
            "INVALID_INVITE_URL",
            "invite URL path must use canonical /r/<room_id> format",
        ));
    };
    if room_seg.is_empty() || room_seg.contains('/') {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::InvalidInviteUrl,
            "INVALID_INVITE_URL",
            "invite URL missing valid room_id segment",
        ));
    }
    let room_id = percent_decode_component(room_seg)?;

    let frag = frag_opt.unwrap_or("");
    let mut has_token = false;
    let mut has_e2ee_key = false;
    let mut mode = "viewer".to_string();
    for pair in frag.split('&').filter(|p| !p.is_empty()) {
        let mut it = pair.splitn(2, '=');
        let key = it.next().unwrap_or("");
        let val = it.next().unwrap_or("");
        match key {
            "t" if !val.is_empty() => {
                let _ = percent_decode_component(val)?;
                has_token = true;
            }
            "k" if !val.is_empty() => {
                let _ = percent_decode_component(val)?;
                has_e2ee_key = true;
            }
            "m" if !val.is_empty() => {
                mode = percent_decode_component(val)?;
            }
            _ => {}
        }
    }
    if !has_token {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::InvalidInviteUrl,
            "MISSING_FRAGMENT_TOKEN",
            "invite URL fragment must contain non-empty t=<token>",
        ));
    }

    Ok(ValidatedInviteUrl {
        redacted_url: redact_invite_url(trimmed),
        origin,
        room_id,
        reach_scope: cls.reach_scope,
        allowed_for_remote: cls.allowed_for_remote,
        has_token,
        has_e2ee_key,
        mode,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn empty_env(_: &str) -> Option<String> {
        None
    }

    #[test]
    fn hard_refuses_loopback_origins_including_obfuscated_forms() {
        let loopback_cases = [
            "http://127.0.0.1:8765",
            "http://127.0.0.1:8765/surface-signal/rooms/room_abc#token=xyz",
            "https://127.0.0.1:8791",
            "http://127.42.0.1:9000",
            "http://0.0.0.0:8765",
            "http://localhost:8765",
            "https://sub.localhost:443",
            "http://[::1]:8765",
            "https://[::1]/r/room-1",
            "http://[::]:8765",
            "http://[::ffff:127.0.0.1]:8765",
            "http://2130706433:8765",
            "http://0x7f000001:8765",
            "http://0177.0.0.1:8765",
            "http://127.1:8765",
        ];
        for url in loopback_cases {
            let cls = classify_origin_reach_scope(url);
            assert_eq!(cls.reach_scope, "loopback", "expected loopback for {url}");
            assert!(!cls.allowed_for_remote, "must refuse remote for {url}");
            assert!(!cls.allow_default_copy_link, "must refuse copy for {url}");
            assert_eq!(cls.reason, "LOOPBACK_REFUSED_FOR_REMOTE");

            let built = build_remote_invite_url(
                &InviteLinkRequest {
                    room_id: "room_abc".into(),
                    token: "tok_secret_123".into(),
                    e2ee_key: Some("k_secret_456".into()),
                    origin: Some(url.into()),
                    ..Default::default()
                },
                empty_env,
            )
            .unwrap();
            assert!(!built.ok, "build_remote_invite_url must refuse {url}");
            assert_eq!(built.status, STATUS_REMOTE_RELAY_NOT_CONFIGURED);
            assert!(built.invite_url.is_none(), "must NOT return URL for {url}");
            assert!(!built.allow_default_copy_link);
            assert_eq!(built.reach_scope, "loopback");
            assert!(built.guidance.as_deref().unwrap_or("").contains(ENV_SHARE_PUBLIC_BASE_URL));
        }
    }

    #[test]
    fn classifies_lan_insecure_http_and_global_https() {
        for lan in [
            "http://10.0.0.5:8791",
            "http://172.16.1.2:8791",
            "http://192.168.1.42:8791",
            "http://169.254.1.10:8791",
            "http://100.64.0.9:8791",
            "http://[fd00::1234]:8791",
            "http://[fe80::1]:8791",
            "http://macbook.local:8791",
            "http://studio:8791",
        ] {
            let cls = classify_origin_reach_scope(lan);
            assert_eq!(cls.reach_scope, "lan", "expected lan for {lan}");
            assert!(!cls.allowed_for_remote);
        }

        for insecure in ["http://join.goxdive.com", "http://89.167.43.191:8791"] {
            let cls = classify_origin_reach_scope(insecure);
            assert_eq!(cls.reach_scope, "insecure_public_http", "expected insecure for {insecure}");
            assert!(!cls.allowed_for_remote);
            assert!(!cls.allow_default_copy_link);
        }

        for global in [
            "https://join.goxdive.com",
            "https://join.goxdive.com:443/extra",
            "https://my-mac.tail1234.ts.net",
            "https://abc.trycloudflare.com",
            "https://89.167.43.191:8443",
        ] {
            let cls = classify_origin_reach_scope(global);
            assert_eq!(cls.reach_scope, "global", "expected global for {global}");
            assert!(cls.allowed_for_remote);
            assert!(cls.allow_default_copy_link);
        }
    }

    #[test]
    fn builds_and_validates_fragment_only_remote_invite_url() {
        let env_map = |k: &str| {
            if k == ENV_SHARE_PUBLIC_BASE_URL {
                Some("https://join.goxdive.com/".to_string())
            } else {
                None
            }
        };
        let built = build_remote_invite_url(
            &InviteLinkRequest {
                room_id: "room_team_42".into(),
                token: "v1.payload.sig+test".into(),
                e2ee_key: Some("AbCdEf0123456789_key".into()),
                require_e2ee_key: true,
                ..Default::default()
            },
            env_map,
        )
        .unwrap();

        assert!(built.ok);
        assert_eq!(built.status, STATUS_OK);
        assert_eq!(built.reach_scope, "global");
        assert!(built.allowed_for_remote);
        assert!(built.allow_default_copy_link);
        assert!(built.token_in_fragment_only);
        assert!(built.has_e2ee_key);
        let url = built.invite_url.unwrap();
        assert!(url.starts_with("https://join.goxdive.com/r/room_team_42#t="));
        assert!(url.contains("&k=AbCdEf0123456789_key"));
        assert!(!url.contains('?'), "query string MUST be empty: {url}");
        assert_eq!(built.redacted_url.as_deref(), Some("https://join.goxdive.com/r/room_team_42"));
        assert!(!built.redacted_url.as_deref().unwrap_or("").contains("payload"));
        assert!(!built.redacted_url.as_deref().unwrap_or("").contains("AbCdEf"));

        let validated = validate_invite_url(&url, true).unwrap();
        assert_eq!(validated.origin, "https://join.goxdive.com");
        assert_eq!(validated.room_id, "room_team_42");
        assert!(validated.has_token);
        assert!(validated.has_e2ee_key);
        assert_eq!(validated.mode, "viewer");
    }

    #[test]
    fn rejects_query_token_and_loopback_in_validate_invite_url() {
        let query_cases = [
            "https://join.goxdive.com/r/room_1?token=secret#t=abc",
            "https://join.goxdive.com/r/room_1?t=secret",
            "https://join.goxdive.com/r/room_1?k=secret#t=abc",
            "https://join.goxdive.com/r/room_1?e2ee_key=secret#t=abc",
        ];
        for bad in query_cases {
            let err = validate_invite_url(bad, true).unwrap_err();
            assert_eq!(err.code, SurfaceBridgeErrorCode::TokenQueryForbidden);
            assert!(!err.message.contains("secret"));
        }

        let err_lb = validate_invite_url(
            "http://127.0.0.1:8765/r/room_1#t=tok&k=key",
            true,
        )
        .unwrap_err();
        assert_eq!(err_lb.code, SurfaceBridgeErrorCode::LoopbackRefusedForRemote);
        assert!(!err_lb.message.contains("tok"));
        assert!(!err_lb.message.contains("key"));
    }

    #[test]
    fn returns_remote_relay_not_configured_when_no_route_has_origin() {
        let manifest = ShareTransportsManifest {
            schema: "trillion.share-transports.v1".into(),
            routes: vec![ShareTransportRoute {
                id: "empty_relay".into(),
                priority: 10,
                enabled: true,
                reach_scope: "global".into(),
                kind: "https_rendezvous".into(),
                origin: None,
                origin_env: Some("UNSET_RELAY_URL".into()),
                ..Default::default()
            }],
            ..Default::default()
        };
        let built = build_remote_invite_url(
            &InviteLinkRequest {
                room_id: "room_9".into(),
                token: "tok_9".into(),
                e2ee_key: Some("key_9".into()),
                transports: Some(manifest),
                ..Default::default()
            },
            empty_env,
        )
        .unwrap();
        assert!(!built.ok);
        assert_eq!(built.status, STATUS_REMOTE_RELAY_NOT_CONFIGURED);
        assert!(built.invite_url.is_none());
        assert!(!built.allow_default_copy_link);
    }

    #[test]
    fn synthetic_data_route_works_with_zero_closed_enums() {
        let manifest = ShareTransportsManifest::from_json_str(
            r#"{
                "schema": "trillion.share-transports.v1",
                "routes": [
                    {
                        "id": "synthetic_corp_relay",
                        "priority": 5,
                        "enabled": true,
                        "reach_scope": "global",
                        "kind": "custom_enterprise_mesh",
                        "origin": "https://relay.corp.example",
                        "label": "Corp Relay"
                    },
                    {
                        "id": "lower_priority_relay",
                        "priority": 20,
                        "enabled": true,
                        "reach_scope": "global",
                        "kind": "https_rendezvous",
                        "origin": "https://join.goxdive.com"
                    }
                ]
            }"#,
        )
        .unwrap();
        let res = resolve_remote_origin(&manifest, empty_env, None, None, None);
        assert!(res.ok);
        assert_eq!(res.route_id.as_deref(), Some("synthetic_corp_relay"));
        assert_eq!(res.origin.as_deref(), Some("https://relay.corp.example"));
    }

    #[test]
    fn embedded_manifest_loads_and_resolves_without_path_leaks() {
        let manifest = ShareTransportsManifest::embedded_default().unwrap();
        assert!(manifest.routes.len() >= 5);
        let res = resolve_remote_origin(&manifest, empty_env, None, None, None);
        assert!(res.ok);
        assert_eq!(res.reach_scope, "global");
        assert_eq!(res.origin.as_deref(), Some("https://join.goxdive.com"));

        // Env override with loopback MUST be rejected cleanly and fall through or refuse.
        let bad_env = |k: &str| {
            if k == ENV_SHARE_PUBLIC_BASE_URL {
                Some("http://127.0.0.1:8765".to_string())
            } else {
                None
            }
        };
        let res2 = resolve_remote_origin(&manifest, bad_env, None, None, None);
        assert!(res2.rejected_candidates.iter().any(|c| c.reason == "LOOPBACK_REFUSED_FOR_REMOTE"));
        assert_ne!(res2.origin.as_deref(), Some("http://127.0.0.1:8765"));
    }
}

impl Default for InviteLinkRequest {
    fn default() -> Self {
        Self {
            room_id: String::new(),
            token: String::new(),
            e2ee_key: None,
            mode: None,
            origin: None,
            custom_origin: None,
            preferred_route_id: None,
            require_e2ee_key: false,
            allow_loopback_local_only: false,
            transports: None,
        }
    }
}
