//! Native Pure-Rust WebRTC Shared-Surface, Grants, PartyRoom, Roster, and DropEnvelope Engine
//! (`crates/xdive-service/src/surfaces_party.rs`).
//!
//! Replaces legacy Python shared-surface hooks in `xdive-service` with zero Python `:8767` dependency:
//! - Shared-surface ops: `surface_share`, `surface_list`, `surface_routes`, `surface_stop`,
//!   `surface_revoke`, `surface_publish`, `surface_join`, `share_grant`,
//!   `share_revoke`, `share_access`, `share_list`
//! - Party/Roster/Drop ops: `party_status`, `party_set_mode`, `party_knock`, `party_respond`,
//!   `roster_list`, `roster_upsert`, `roster_presence`, `drop_send`, `drop_list`, `drop_ack`
//! - Open DATA-driven global reachability ladder (`share-transports.json`), fail-closed
//!   `classify_origin_reach_scope`, Decide-Once probe cache, zero-knowledge `#t=...&k=...` E2EE
//!   fragment minting, and `<500 ms` `DELETE /rooms/:id` revocation loaded from
//!   `tools/share-live-screens-and-surfaces/read-data/*.json` (plus app bundle Resources) with safe
//!   built-in defaults. Zero closed transport enums, zero hardcoded `127.0.0.1:8765/surface-signal`.

use crate::room_bridge::{RoomBridge, RoomLink};
use crate::state::{now_unix_ms, sha256_hex, ServiceError, ServiceState};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, VecDeque};
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{Ipv4Addr, Ipv6Addr};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Mutex, OnceLock, Weak};
use std::time::{SystemTime, UNIX_EPOCH};

static RAND_SEQ: AtomicU64 = AtomicU64::new(1);

fn random_bytes(bytes_len: usize) -> Vec<u8> {
    let mut buf = vec![0u8; bytes_len];
    if let Ok(mut f) = fs::File::open("/dev/urandom") {
        if f.read_exact(&mut buf).is_ok() {
            return buf;
        }
    }
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(1);
    let mut s = (nanos as u64)
        ^ ((nanos >> 64) as u64)
        ^ ((std::process::id() as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15))
        ^ RAND_SEQ.fetch_add(1, Ordering::Relaxed);
    for b in &mut buf {
        s = s
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        *b = (s >> 56) as u8;
    }
    buf
}

pub(crate) fn random_hex(bytes_len: usize) -> String {
    hex_encode(&random_bytes(bytes_len))
}

fn random_e2ee_root_key() -> String {
    surface_bridge_engine::room_crypto::b64url_encode(&random_bytes(32))
}

fn build_fragment_join_url(origin: &str, room_id: &str, token: &str, e2ee_key: &str, mode: Option<&str>) -> String {
    let base = origin.trim().trim_end_matches('/');
    let mut url = format!("{base}/r/{room_id}#t={token}&k={e2ee_key}");
    if let Some(m) = mode {
        if !m.is_empty() && m != "viewer" {
            url.push_str("&m=");
            url.push_str(m);
        }
    }
    url
}

/// A friend's link says whose it is, so nobody else can answer as the host (`checkConnectionProof` in person_key.mjs).
fn naming_the_host(url: String, fingerprint: Option<&str>) -> String {
    match fingerprint {
        Some(fingerprint) => format!("{url}&f={fingerprint}"),
        None => url,
    }
}

/// The fingerprint of this Mac's own key, from the file the app keeps it in (`RoomPersonKey.kept`).
fn host_fingerprint(file: &Path) -> Option<String> {
    let kept: Value = serde_json::from_str(&fs::read_to_string(file).ok()?).ok()?;
    let fingerprint = kept["fingerprint"].as_str()?;
    let is_one = fingerprint.len() == 43 && fingerprint.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
    is_one.then(|| fingerprint.to_string())
}

fn append_e2ee_key_to_url(url: &str, e2ee_key: &str) -> String {
    if e2ee_key.is_empty() {
        return url.to_string();
    }
    if url.contains("#") {
        if url.contains("&k=") || url.contains("#k=") {
            url.to_string()
        } else {
            format!("{url}&k={e2ee_key}")
        }
    } else {
        format!("{url}#k={e2ee_key}")
    }
}

// ------------------------------------------------------------------ Fail-Closed Reach Scope Classifier & Decide-Once Ladder

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct OriginClassification {
    pub reach_scope: String,
    pub allowed_for_remote: bool,
    pub allow_default_copy_link: bool,
    pub normalized_origin: Option<String>,
    pub hostname: Option<String>,
    pub protocol: Option<String>,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct ProbeOutcome {
    pub ok: bool,
    pub status: u16,
    pub latency_ms: u64,
    pub reason: String,
}

pub type ProbeFn = Arc<dyn Fn(&str, &str, u64) -> ProbeOutcome + Send + Sync>;

fn classify_ipv4(ip: Ipv4Addr) -> &'static str {
    let [a, b, _, _] = ip.octets();
    if a == 127 || a == 0 {
        return "loopback";
    }
    if a == 10
        || (a == 172 && (16..=31).contains(&b))
        || (a == 192 && b == 168)
        || (a == 169 && b == 254)
        || (a == 100 && (64..=127).contains(&b))
    {
        return "lan";
    }
    "public"
}

fn classify_ipv6(ip: Ipv6Addr) -> &'static str {
    if let Some(v4) = ip.to_ipv4_mapped() {
        return classify_ipv4(v4);
    }
    if ip.is_loopback() || ip.is_unspecified() {
        return "loopback";
    }
    let seg0 = ip.segments()[0];
    if (seg0 & 0xfe00) == 0xfc00 || (seg0 & 0xffc0) == 0xfe80 {
        return "lan";
    }
    "public"
}

/// Fail-closed origin reachability classifier matching `reachability_ladder.mjs#classifyOriginReachScope`.
pub fn classify_origin_reach_scope(input_url: &str) -> OriginClassification {
    let trimmed = input_url.trim();
    if trimmed.is_empty() {
        return OriginClassification {
            reach_scope: "invalid".to_string(),
            allowed_for_remote: false,
            allow_default_copy_link: false,
            normalized_origin: None,
            hostname: None,
            protocol: None,
            reason: "EMPTY_ORIGIN_URL".to_string(),
        };
    }

    let Some((scheme_raw, rest)) = trimmed.split_once("://") else {
        return OriginClassification {
            reach_scope: "invalid".to_string(),
            allowed_for_remote: false,
            allow_default_copy_link: false,
            normalized_origin: None,
            hostname: None,
            protocol: None,
            reason: "MALFORMED_ORIGIN_URL".to_string(),
        };
    };
    let scheme = scheme_raw.to_ascii_lowercase();
    if scheme != "http" && scheme != "https" {
        return OriginClassification {
            reach_scope: "invalid".to_string(),
            allowed_for_remote: false,
            allow_default_copy_link: false,
            normalized_origin: None,
            hostname: None,
            protocol: Some(format!("{scheme}:")),
            reason: "UNSUPPORTED_PROTOCOL".to_string(),
        };
    }

    let authority_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    if authority.is_empty() {
        return OriginClassification {
            reach_scope: "invalid".to_string(),
            allowed_for_remote: false,
            allow_default_copy_link: false,
            normalized_origin: None,
            hostname: None,
            protocol: Some(format!("{scheme}:")),
            reason: "MALFORMED_ORIGIN_URL".to_string(),
        };
    }
    let host_port = authority.rsplit('@').next().unwrap_or(authority);
    let (raw_host, port_opt): (&str, Option<&str>) = if let Some(after_open) = host_port.strip_prefix('[') {
        let Some((v6_host, after_close)) = after_open.split_once(']') else {
            return OriginClassification {
                reach_scope: "invalid".to_string(),
                allowed_for_remote: false,
                allow_default_copy_link: false,
                normalized_origin: None,
                hostname: None,
                protocol: Some(format!("{scheme}:")),
                reason: "INVALID_IPV6_HOST".to_string(),
            };
        };
        let port = after_close.strip_prefix(':').filter(|p| !p.is_empty());
        (v6_host, port)
    } else if let Some((h, p)) = host_port.rsplit_once(':') {
        if !h.contains(':') && p.chars().all(|c| c.is_ascii_digit()) && !p.is_empty() {
            (h, Some(p))
        } else {
            (host_port, None)
        }
    } else {
        (host_port, None)
    };

    let host_clean = raw_host.trim().to_ascii_lowercase().trim_end_matches('.').to_string();
    if host_clean.is_empty() {
        return OriginClassification {
            reach_scope: "invalid".to_string(),
            allowed_for_remote: false,
            allow_default_copy_link: false,
            normalized_origin: None,
            hostname: None,
            protocol: Some(format!("{scheme}:")),
            reason: "MALFORMED_ORIGIN_URL".to_string(),
        };
    }

    let norm_host = if host_clean.contains(':') {
        format!("[{host_clean}]")
    } else {
        host_clean.clone()
    };
    let normalized_origin = match port_opt {
        Some("80") if scheme == "http" => format!("{scheme}://{norm_host}"),
        Some("443") if scheme == "https" => format!("{scheme}://{norm_host}"),
        Some(p) => format!("{scheme}://{norm_host}:{p}"),
        None => format!("{scheme}://{norm_host}"),
    };
    let proto_colon = format!("{scheme}:");

    if host_clean == "localhost"
        || host_clean.ends_with(".localhost")
        || host_clean == "0.0.0.0"
        || host_clean == "::"
        || host_clean == "::1"
    {
        return OriginClassification {
            reach_scope: "loopback".to_string(),
            allowed_for_remote: false,
            allow_default_copy_link: false,
            normalized_origin: Some(normalized_origin),
            hostname: Some(host_clean),
            protocol: Some(proto_colon),
            reason: "LOOPBACK_REFUSED_FOR_REMOTE".to_string(),
        };
    }

    if let Ok(ip4) = host_clean.parse::<Ipv4Addr>() {
        return match classify_ipv4(ip4) {
            "loopback" => OriginClassification {
                reach_scope: "loopback".to_string(),
                allowed_for_remote: false,
                allow_default_copy_link: false,
                normalized_origin: Some(normalized_origin),
                hostname: Some(host_clean),
                protocol: Some(proto_colon),
                reason: "LOOPBACK_REFUSED_FOR_REMOTE".to_string(),
            },
            "lan" => OriginClassification {
                reach_scope: "lan".to_string(),
                allowed_for_remote: false,
                allow_default_copy_link: true,
                normalized_origin: Some(normalized_origin),
                hostname: Some(host_clean),
                protocol: Some(proto_colon),
                reason: "LAN_ONLY_ORIGIN".to_string(),
            },
            _ if scheme != "https" => OriginClassification {
                reach_scope: "insecure_public_http".to_string(),
                allowed_for_remote: false,
                allow_default_copy_link: false,
                normalized_origin: Some(normalized_origin),
                hostname: Some(host_clean),
                protocol: Some(proto_colon),
                reason: "PUBLIC_HTTP_TLS_REQUIRED".to_string(),
            },
            _ => OriginClassification {
                reach_scope: "global".to_string(),
                allowed_for_remote: true,
                allow_default_copy_link: true,
                normalized_origin: Some(normalized_origin),
                hostname: Some(host_clean),
                protocol: Some(proto_colon),
                reason: "PUBLIC_HTTPS_ORIGIN".to_string(),
            },
        };
    }

    if host_clean.contains(':') {
        let stripped_zone = host_clean.split('%').next().unwrap_or(&host_clean);
        if let Ok(ip6) = stripped_zone.parse::<Ipv6Addr>() {
            return match classify_ipv6(ip6) {
                "loopback" => OriginClassification {
                    reach_scope: "loopback".to_string(),
                    allowed_for_remote: false,
                    allow_default_copy_link: false,
                    normalized_origin: Some(normalized_origin),
                    hostname: Some(host_clean),
                    protocol: Some(proto_colon),
                    reason: "LOOPBACK_REFUSED_FOR_REMOTE".to_string(),
                },
                "lan" => OriginClassification {
                    reach_scope: "lan".to_string(),
                    allowed_for_remote: false,
                    allow_default_copy_link: true,
                    normalized_origin: Some(normalized_origin),
                    hostname: Some(host_clean),
                    protocol: Some(proto_colon),
                    reason: "LAN_ONLY_ORIGIN".to_string(),
                },
                _ if scheme != "https" => OriginClassification {
                    reach_scope: "insecure_public_http".to_string(),
                    allowed_for_remote: false,
                    allow_default_copy_link: false,
                    normalized_origin: Some(normalized_origin),
                    hostname: Some(host_clean),
                    protocol: Some(proto_colon),
                    reason: "PUBLIC_HTTP_TLS_REQUIRED".to_string(),
                },
                _ => OriginClassification {
                    reach_scope: "global".to_string(),
                    allowed_for_remote: true,
                    allow_default_copy_link: true,
                    normalized_origin: Some(normalized_origin),
                    hostname: Some(host_clean),
                    protocol: Some(proto_colon),
                    reason: "PUBLIC_HTTPS_ORIGIN".to_string(),
                },
            };
        }
        return OriginClassification {
            reach_scope: "invalid".to_string(),
            allowed_for_remote: false,
            allow_default_copy_link: false,
            normalized_origin: None,
            hostname: Some(host_clean),
            protocol: Some(proto_colon),
            reason: "INVALID_IPV6_HOST".to_string(),
        };
    }

    if host_clean.ends_with(".local")
        || host_clean.ends_with(".lan")
        || host_clean.ends_with(".internal")
        || host_clean.ends_with(".home.arpa")
        || !host_clean.contains('.')
    {
        return OriginClassification {
            reach_scope: "lan".to_string(),
            allowed_for_remote: false,
            allow_default_copy_link: true,
            normalized_origin: Some(normalized_origin),
            hostname: Some(host_clean),
            protocol: Some(proto_colon),
            reason: "LAN_LOCAL_HOSTNAME".to_string(),
        };
    }

    if scheme != "https" {
        return OriginClassification {
            reach_scope: "insecure_public_http".to_string(),
            allowed_for_remote: false,
            allow_default_copy_link: false,
            normalized_origin: Some(normalized_origin),
            hostname: Some(host_clean),
            protocol: Some(proto_colon),
            reason: "PUBLIC_HTTP_TLS_REQUIRED".to_string(),
        };
    }

    OriginClassification {
        reach_scope: "global".to_string(),
        allowed_for_remote: true,
        allow_default_copy_link: true,
        normalized_origin: Some(normalized_origin),
        hostname: Some(host_clean),
        protocol: Some(proto_colon),
        reason: "PUBLIC_HTTPS_ORIGIN".to_string(),
    }
}

struct TempFileGuard(PathBuf);
impl Drop for TempFileGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

fn write_ephemeral_curl_config(bearer_token: Option<&str>) -> Option<TempFileGuard> {
    let token = bearer_token.map(str::trim).filter(|s| !s.is_empty())?;
    let path = std::env::temp_dir().join(format!(
        "xdive-share-hdr-{}-{}.cfg",
        std::process::id(),
        random_hex(6)
    ));
    let safe = token.replace(['"', '\n', '\r'], "");
    let cfg = format!("header = \"Authorization: Bearer {safe}\"\n");
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        if let Ok(mut f) = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)
        {
            if f.write_all(cfg.as_bytes()).is_ok() {
                return Some(TempFileGuard(path));
            }
        }
    }
    #[cfg(not(unix))]
    {
        if fs::write(&path, cfg).is_ok() {
            return Some(TempFileGuard(path));
        }
    }
    None
}

pub(crate) fn http_json_request(
    method: &str,
    url: &str,
    bearer_token: Option<&str>,
    body: Option<&Value>,
    timeout_ms: u64,
) -> Result<(u16, Value), String> {
    let secs = ((timeout_ms.max(400)) as f64 / 1000.0).min(15.0);
    let secs_str = format!("{secs:.2}");
    let _cfg_guard = write_ephemeral_curl_config(bearer_token);

    let mut cmd = Command::new("/usr/bin/curl");
    cmd.args([
        "-sS",
        "--max-redirs",
        "0",
        "--connect-timeout",
        &secs_str,
        "--max-time",
        &secs_str,
        "-X",
        method,
        "-H",
        "Accept: application/json",
        "-w",
        "\n%{http_code}",
    ]);
    if let Some(ref guard) = _cfg_guard {
        cmd.arg("--config").arg(&guard.0);
    }
    let body_bytes = if let Some(val) = body {
        cmd.args(["-H", "Content-Type: application/json", "--data-binary", "@-"]);
        Some(serde_json::to_vec(val).unwrap_or_else(|_| b"{}".to_vec()))
    } else {
        None
    };
    cmd.arg(url);
    cmd.stdin(if body_bytes.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let mut child = cmd.spawn().map_err(|e| format!("spawn curl: {e}"))?;
    if let Some(bytes) = body_bytes {
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(&bytes);
        }
    }
    let out = child
        .wait_with_output()
        .map_err(|e| format!("wait curl: {e}"))?;
    if !out.status.success() && out.stdout.is_empty() {
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(if stderr.is_empty() {
            format!("curl exit {}", out.status)
        } else {
            stderr
        });
    }
    let text = String::from_utf8_lossy(&out.stdout);
    let (raw_body, code_str) = text
        .rsplit_once('\n')
        .unwrap_or(("", text.trim()));
    let status = code_str.trim().parse::<u16>().unwrap_or(0);
    let parsed = serde_json::from_str::<Value>(raw_body.trim()).unwrap_or(Value::Null);
    Ok((status, parsed))
}

fn default_health_probe(origin: &str, health_path: &str, timeout_ms: u64) -> ProbeOutcome {
    let start = now_unix_ms().max(0) as u64;
    let target = format!("{}{}", origin.trim_end_matches('/'), health_path);
    match http_json_request("GET", &target, None, None, timeout_ms) {
        Ok((200, body)) => {
            let latency_ms = (now_unix_ms().max(0) as u64).saturating_sub(start);
            if body.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                ProbeOutcome {
                    ok: true,
                    status: 200,
                    latency_ms,
                    reason: "OK".to_string(),
                }
            } else {
                ProbeOutcome {
                    ok: false,
                    status: 200,
                    latency_ms,
                    reason: "HEALTHZ_NOT_OK".to_string(),
                }
            }
        }
        Ok((status, _)) => ProbeOutcome {
            ok: false,
            status,
            latency_ms: (now_unix_ms().max(0) as u64).saturating_sub(start),
            reason: format!("HTTP_{status}"),
        },
        Err(err) => ProbeOutcome {
            ok: false,
            status: 0,
            latency_ms: (now_unix_ms().max(0) as u64).saturating_sub(start),
            reason: err,
        },
    }
}

fn locate_signal_server_script(roots: &[PathBuf]) -> Option<PathBuf> {
    let rels = [
        "tools/share-live-screens-and-surfaces/do-work/signal_server.mjs",
        "Contents/Resources/brain/tools/share-live-screens-and-surfaces/do-work/signal_server.mjs",
    ];
    for root in roots {
        for rel in &rels {
            let cand = root.join(rel);
            if cand.is_file() {
                return Some(cand);
            }
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            for up in [
                dir.join("../Resources/brain/tools/share-live-screens-and-surfaces/do-work/signal_server.mjs"),
                dir.join("../../tools/share-live-screens-and-surfaces/do-work/signal_server.mjs"),
            ] {
                if up.is_file() {
                    return Some(up);
                }
            }
        }
    }
    None
}

pub(crate) fn spawn_ephemeral_signal_server(roots: &[PathBuf]) -> Result<(Child, String), String> {
    let script = locate_signal_server_script(roots)
        .ok_or_else(|| "tools/share-live-screens-and-surfaces/do-work/signal_server.mjs not found".to_string())?;
    let mut cmd = Command::new("node");
    cmd.arg(&script)
        .arg("--host")
        .arg("127.0.0.1")
        .arg("--port")
        .arg("0")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let mut child = cmd.spawn().map_err(|e| format!("spawn signal_server.mjs: {e}"))?;
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| "signal_server.mjs stdout unavailable".to_string())?;
    let mut reader = BufReader::new(stdout);
    let mut buf = String::new();
    let mut depth: i32 = 0;
    let mut started = false;
    for _ in 0..64 {
        let mut line = String::new();
        match reader.read_line(&mut line) {
            Ok(0) => break,
            Ok(_) => {
                for ch in line.chars() {
                    if ch == '{' {
                        depth += 1;
                        started = true;
                    } else if ch == '}' {
                        depth -= 1;
                    }
                }
                buf.push_str(&line);
                if started && depth <= 0 {
                    break;
                }
            }
            Err(_) => break,
        }
    }
    let parsed: Value = serde_json::from_str(buf.trim()).map_err(|e| {
        let _ = child.kill();
        let _ = child.wait();
        format!("parse signal_server.mjs ready JSON: {e}")
    })?;
    let port = parsed
        .pointer("/listening/port")
        .and_then(|v| v.as_u64())
        .filter(|&p| p > 0)
        .ok_or_else(|| {
            let _ = child.kill();
            let _ = child.wait();
            "signal_server.mjs did not report an ephemeral listening port".to_string()
        })?;
    Ok((child, format!("http://127.0.0.1:{port}")))
}

fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

fn now_iso_utc() -> String {
    // Simple RFC 3339 UTC timestamp from Unix seconds (zero chrono dep)
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    unix_seconds_to_iso(secs)
}

fn unix_seconds_to_iso(secs: u64) -> String {
    let days = (secs / 86400) as i64;
    let rem = secs % 86400;
    let h = rem / 3600;
    let m = (rem % 3600) / 60;
    let s = rem % 60;
    // Civil date from days since 1970-01-01 (Howard Hinnant algorithm)
    let z = days + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = (z - era * 146097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let mo = if mp < 10 { mp + 3 } else { mp - 9 };
    let yr = if mo <= 2 { y + 1 } else { y };
    format!("{yr:04}-{mo:02}-{d:02}T{h:02}:{m:02}:{s:02}Z")
}

fn clean_target_id(raw: &str) -> String {
    raw.trim().replace('/', ":")
}

fn share_grant_address(target_type: &str, target_id: &str) -> String {
    let tt = target_type.trim();
    let tid = clean_target_id(target_id);
    format!("grant:{tt}:{tid}")
}

// ------------------------------------------------------------------ DATA Structures

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShareGrantRecord {
    pub grant: String,
    pub target_type: String,
    pub target_id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub principals: Vec<String>,
    #[serde(default)]
    pub actor_capabilities: BTreeMap<String, Vec<String>>,
    #[serde(default)]
    pub until: Option<String>,
    #[serde(default)]
    pub link_key_digest: Option<String>,
    #[serde(default)]
    pub active: bool,
    pub created_at: String,
    pub updated_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PublishedSurface {
    pub surface_id: String,
    pub title: String,
    pub kind: String,
    pub width: f64,
    pub height: f64,
    pub acl_mode: String,
    pub owner_actor: String,
    #[serde(default)]
    pub layer_path: String,
    #[serde(default)]
    pub provider_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SurfaceInvite {
    pub actor_id: String,
    pub acl_mode: String,
    pub token_digest: String,
    pub join_url: String,
    #[serde(default)]
    pub allowed_surfaces: Option<Vec<String>>,
    pub created_at: String,
}

#[derive(Debug, Clone, Default)]
struct SharedSurfaceRoom {
    room_id: String,
    signal_url: String,
    transport_id: String,
    reach_scope: String,
    allow_default_copy_link: bool,
    plain_status: String,
    host_actor: String,
    host_token: String,
    e2ee_key: String,
    /// The fingerprint friends' links name the host by. None where the server does not pass the proof on.
    host_proof: Option<String>,
    host_url: String,
    public_url: Option<String>,
    remote_backed: bool,
    room_pass_needed: bool,
    revoked: bool,
    /// When the passes to this room run out.
    ends_at_ms: i64,
    invites: BTreeMap<String, SurfaceInvite>,
    surfaces: BTreeMap<String, PublishedSurface>,
    /// The room's live overlay on this Mac. Set when the room is opened.
    bridge: Option<RoomBridge>,
}

#[derive(Debug, Clone)]
struct CachedReachabilityVerdict {
    cache_key: String,
    route_id: String,
    route_label: String,
    route_kind: String,
    origin: Option<String>,
    reach_scope: String,
    allowed_for_remote: bool,
    allow_default_copy_link: bool,
    plain_status: String,
    primary_action: String,
    secondary_action: Option<String>,
    decided_at_ms: u64,
    expires_at_ms: u64,
    available_routes: Vec<Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PersistedGrantsFile {
    records: BTreeMap<String, ShareGrantRecord>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
struct PersistedPartyFile {
    schema_version: String,
    rooms: BTreeMap<String, Value>,
    knocks: BTreeMap<String, Value>,
    roster: BTreeMap<String, Value>,
    grants: BTreeMap<String, Value>,
    sessions: BTreeMap<String, BTreeMap<String, Value>>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
struct PersistedDropsFile {
    schema_version: String,
    drops: Vec<Value>,
    refusals: Vec<Value>,
}

const MAX_CURSOR_HANDOFFS_PER_ROOM: usize = 64;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CursorHandoffEvent {
    pub seq: u64,
    pub handoff_id: String,
    pub room_id: String,
    pub from_device_id: String,
    pub to_device_id: String,
    pub from_edge: String,
    pub to_edge: String,
    pub normalized_y: f64,
    pub velocity_pt_s: f64,
    pub sent_mono_ms: i64,
    #[serde(default)]
    pub cursor_skin_id: Option<String>,
    #[serde(default)]
    pub peer_id: Option<String>,
    pub received_at_ms: i64,
}

#[derive(Debug, Clone, Default)]
struct CursorHandoffRoomState {
    next_seq: u64,
    ring: VecDeque<CursorHandoffEvent>,
}

struct SurfacesPartyInner {
    rooms: BTreeMap<String, SharedSurfaceRoom>,
    active_room_id: Option<String>,
    default_active_room_id: String,
    local_signal_child: Option<Child>,
    grants: BTreeMap<String, ShareGrantRecord>,
    party: PersistedPartyFile,
    drops: PersistedDropsFile,
    grants_path: PathBuf,
    party_path: PathBuf,
    drops_path: PathBuf,
    discovery_roots: Vec<PathBuf>,
    share_transports: Value,
    surface_policies: Value,
    party_policies: Value,
    drop_channels: Value,
    reachability_cache: Option<CachedReachabilityVerdict>,
    total_probes_executed: u64,
    probe_override: Option<ProbeFn>,
    cursor_handoffs: BTreeMap<String, CursorHandoffRoomState>,
    room_mark_keys: BTreeMap<(String, String, String, String), String>,
    room_mark_seq: u64,
}

impl Drop for SurfacesPartyInner {
    fn drop(&mut self) {
        if let Some(mut child) = self.local_signal_child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

/// The `room.message.out` data for one message the app sends to the friends.
fn room_message_out(room_id: &str, out: &crate::room_bridge::OutMessage) -> Value {
    json!({ "room_id": room_id, "to_actor": Value::Null, "from_actor": out.from_actor, "lane": out.lane, "payload": out.payload })
}

/// The app's connection on /v1/session. Room messages go out on it, and only the owner's app has one.
struct AppLink {
    session_id: String,
    tx: mpsc::Sender<String>,
}

pub struct SurfacesPartyStore {
    inner: Mutex<SurfacesPartyInner>,
    control_change: Mutex<()>,
    /// The service itself, so room items can be shown on the owner's screen. Set once at start.
    owner: OnceLock<Weak<ServiceState>>,
    app_link: Mutex<Option<AppLink>>,
    /// Where the app keeps this Mac's own key.
    person_key_file: PathBuf,
}

impl SurfacesPartyStore {
    pub(crate) fn speech_silence(&self, voice_requested: bool) -> Option<(&'static str, &'static str)> {
        let guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let (_, posture, _, _) = resolve_actor_posture_locked(&guard, OWNER, None);
        match posture.as_str() {
            "lock" => Some(("voice_locked", "Replies are silent while xDive is locked")),
            "dnd" if !voice_requested => Some(("quiet_hours", "Quiet hours or Do Not Disturb are active")),
            _ => None,
        }
    }

    pub fn attach_owner(&self, owner: Weak<ServiceState>) {
        let _ = self.owner.set(owner);
    }

    /// The service itself, for work that goes on after the call that asked for it. Nothing once it has stopped.
    pub(crate) fn owner(&self) -> Option<Arc<ServiceState>> {
        self.owner.get()?.upgrade()
    }

    /// The owner's app connected. The newest connection is the one room messages go to. Anything
    /// that was lost while it was away is sent again: every drawing still on screen, and each
    /// person's newest cursor. The locks are released before anything is sent.
    pub fn attach_app_link(&self, session_id: &str, tx: mpsc::Sender<String>) {
        if let Ok(mut link) = self.app_link.lock() {
            *link = Some(AppLink { session_id: session_id.to_string(), tx });
        }
        let rooms: Vec<(String, RoomBridge)> = match self.inner.lock() {
            Ok(g) => g.rooms.iter().filter_map(|(id, r)| r.bridge.clone().map(|b| (id.clone(), b))).collect(),
            Err(_) => Vec::new(),
        };
        for (room_id, bridge) in rooms {
            for out in bridge.replay() {
                self.send_to_app("room.message.out", room_message_out(&room_id, &out));
            }
        }
    }

    pub fn detach_app_link(&self, session_id: &str) {
        if let Ok(mut link) = self.app_link.lock() {
            if link.as_ref().is_some_and(|l| l.session_id == session_id) {
                *link = None;
            }
        }
    }

    /// Sends one event on the app's connection. False when no app is connected. The lock is only
    /// held to copy the sender out, never while sending.
    fn send_to_app(&self, kind: &str, data: Value) -> bool {
        let (session, tx) = {
            let Ok(link) = self.app_link.lock() else { return false };
            let Some(link) = link.as_ref() else { return false };
            (link.session_id.clone(), link.tx.clone())
        };
        let frame = json!({
            "type": kind,
            "id": format!("room-{}", random_hex(6)),
            "session": session,
            "ts": now_unix_ms() as f64 / 1000.0,
            "data": data,
        });
        tx.send(frame.to_string()).is_ok()
    }

    fn room_bridge(&self, room_id: &str) -> Result<RoomBridge, ServiceError> {
        let g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        g.rooms
            .get(room_id)
            .and_then(|r| r.bridge.clone())
            .ok_or_else(|| ServiceError::NotFound(format!("no live room '{room_id}'")))
    }

    /// `room.message.in` from the owner's app: a friend's sealed message, with the person whose
    /// connection carried it. Only the owner's own app may send it.
    pub fn room_message_in(&self, state: &ServiceState, data: &Value) -> Result<Value, ServiceError> {
        let room_id = data.get("room_id").and_then(Value::as_str).unwrap_or("");
        let from_actor = data.get("from_actor").and_then(Value::as_str).unwrap_or("");
        let payload = data.get("payload").and_then(Value::as_str).unwrap_or("");
        let bridge = self.room_bridge(room_id)?;
        let stop_gen = bridge.stop_generation();
        let shown = bridge.receive(state, from_actor, payload).map_err(|e| {
            if e.acl_code.starts_with("ACL_") {
                ServiceError::Forbidden(e.message)
            } else {
                ServiceError::BadRequest(e.message)
            }
        })?;
        // A friend's cursor goes to the app as its own frame: whose is the checked sender.
        for frame in crate::room_bridge::cursor_frames(room_id, &shown) {
            self.send_to_app("room.cursor.show", frame);
        }
        // Host-approved control inputs go strictly through ONE Door (`room.control.input`), tagged with stop_generation (H4/H6).
        let control_frames = crate::room_bridge::control_input_frames(room_id, from_actor, stop_gen, &shown);
        for frame in &control_frames {
            self.send_to_app("room.control.input", frame.clone());
        }
        Ok(json!({ "ok": true, "room_id": room_id, "shown": shown.len(), "control_forwarded": control_frames.len() }))
    }

    /// `room.item.local` from the owner's app: a point, drawing, sticker or erase that the owner's
    /// overlay shows on the shared screen. `origin` must say `owner`, so a friend's item is never sent
    /// out. With no share on, nothing is sent.
    pub fn room_item_local(&self, data: &Value) -> Result<Value, ServiceError> {
        let room_id = data.get("room_id").and_then(Value::as_str).unwrap_or("").to_string();
        if data.get("origin").and_then(Value::as_str) != Some("owner") {
            return Err(ServiceError::Forbidden("only an item the owner's screen shows as the owner's can be shared".to_string()));
        }
        let Some(event) = data.get("event").and_then(Value::as_object) else {
            return Err(ServiceError::BadRequest("room.item.local requires event".to_string()));
        };
        let actor = event.get("actor_id").and_then(Value::as_str).unwrap_or("").trim().to_string();
        if actor.is_empty() {
            return Err(ServiceError::BadRequest("room.item.local event needs actor_id".to_string()));
        }
        let bridge = match self.room_bridge(&room_id) {
            Ok(b) => b,
            Err(_) => return Ok(json!({ "ok": true, "room_id": room_id, "sent": false, "reason": "no share" })),
        };
        if bridge.is_friend(&actor) {
            return Err(ServiceError::Forbidden(format!("'{actor}' is a friend: a friend's item is never sent out")));
        }
        // A point or a click carries only its position. Words belong to drawings and stickers only.
        let mut ev = event.clone();
        if ev.get("kind").and_then(Value::as_str) == Some("cursor") {
            ev.retain(|k, _| matches!(k.as_str(), "kind" | "surface_id" | "actor_id" | "actor_kind" | "u" | "v" | "item_id" | "name" | "color" | "state" | "say" | "did" | "gone"));
        }
        let out = bridge
            .share_local(&Value::Object(ev))
            .map_err(|e| ServiceError::BadRequest(e.message))?;
        let sent = match out {
            Some(out) => self.send_to_app("room.message.out", room_message_out(&room_id, &out)),
            None => false,
        };
        Ok(json!({ "ok": true, "room_id": room_id, "sent": sent }))
    }

    /// `room.person.left` from the owner's app: a person left the room (`removed` false) or was removed.
    pub fn room_person_left(&self, data: &Value) -> Result<Value, ServiceError> {
        let room_id = data.get("room_id").and_then(Value::as_str).unwrap_or("");
        let actor = data.get("actor_id").and_then(Value::as_str).map(str::trim).unwrap_or("");
        let removed = data.get("removed").and_then(Value::as_bool).unwrap_or(false);
        if actor.is_empty() {
            return Err(ServiceError::BadRequest("room.person.left requires actor_id".to_string()));
        }
        let bridge = self.room_bridge(room_id)?;
        if removed {
            bridge.remove_actor(actor);
        } else {
            bridge.forget_actor(actor);
        }
        self.send_to_app("room.cursor.forget", json!({ "room_id": room_id, "whose": actor }));
        Ok(json!({ "ok": true, "room_id": room_id, "actor_id": actor, "removed": removed }))
    }

    pub fn new(data_dir: &Path, discovery_roots: &[PathBuf]) -> Self {
        let grants_path = data_dir.join("share-grants.json");
        let party_path = data_dir.join("party-state.json");
        let drops_path = data_dir.join("drops-state.json");

        let share_transports =
            load_read_data_json(discovery_roots, "share-transports.json").unwrap_or_else(default_share_transports);
        let surface_policies =
            load_read_data_json(discovery_roots, "surface-policies.json").unwrap_or_else(default_surface_policies);
        let party_policies =
            load_read_data_json(discovery_roots, "party-policies.json").unwrap_or_else(default_party_policies);
        let drop_channels =
            load_read_data_json(discovery_roots, "drop-channels.json").unwrap_or_else(default_drop_channels);

        let grants = fs::read_to_string(&grants_path)
            .ok()
            .and_then(|s| serde_json::from_str::<PersistedGrantsFile>(&s).ok())
            .map(|f| f.records)
            .unwrap_or_default();

        let party = fs::read_to_string(&party_path)
            .ok()
            .and_then(|s| serde_json::from_str::<PersistedPartyFile>(&s).ok())
            .unwrap_or_else(|| PersistedPartyFile {
                schema_version: "party-state-v1".to_string(),
                ..Default::default()
            });

        let drops = fs::read_to_string(&drops_path)
            .ok()
            .and_then(|s| serde_json::from_str::<PersistedDropsFile>(&s).ok())
            .unwrap_or_else(|| PersistedDropsFile {
                schema_version: "drops-state-v1".to_string(),
                ..Default::default()
            });

        Self {
            inner: Mutex::new(SurfacesPartyInner {
                rooms: BTreeMap::new(),
                active_room_id: None,
                default_active_room_id: "main".to_string(),
                local_signal_child: None,
                grants,
                party,
                drops,
                grants_path,
                party_path,
                drops_path,
                discovery_roots: discovery_roots.to_vec(),
                share_transports,
                surface_policies,
                party_policies,
                drop_channels,
                reachability_cache: None,
                total_probes_executed: 0,
                probe_override: None,
                cursor_handoffs: BTreeMap::new(),
                room_mark_keys: BTreeMap::new(),
                room_mark_seq: 0,
            }),
            owner: OnceLock::new(),
            control_change: Mutex::new(()),
            app_link: Mutex::new(None),
            person_key_file: data_dir.join("room-person-key.json"),
        }
    }

    #[cfg(test)]
    pub fn with_test_transports_and_probe(
        data_dir: &Path,
        discovery_roots: &[PathBuf],
        share_transports: Value,
        probe: ProbeFn,
    ) -> Self {
        let store = Self::new(data_dir, discovery_roots);
        if let Ok(mut g) = store.inner.lock() {
            g.share_transports = share_transports;
            g.probe_override = Some(probe);
            g.reachability_cache = None;
        }
        store
    }

    // ------------------------------------------------------------------ Shared Surface & Share Ops

    pub fn dispatch_surface_op(
        &self,
        state: &ServiceState,
        op: &str,
        req: &Map<String, Value>,
        client: Option<&str>,
    ) -> Result<Value, ServiceError> {
        let session = crate::grants::resolve_user_session(state, client);
        let restricted = !session.may(crate::grants::Grant::ManageRoom);
        let room_grant = || {
            req.get("target_type").or_else(|| req.get("scope")).and_then(Value::as_str).map(str::trim) == Some("surface-room")
                || req.get("grant").and_then(Value::as_str).is_some_and(|g| g.trim().starts_with("grant:surface-room:"))
        };
        match op {
            "surface_share" if !session.may(crate::grants::Grant::PublishScreen) => Ok(json!({
                "ok": false, "shared": false,
                "message": "Ask the person to open \"Share with friends\" in xDive. Use xdive_surface_publish for your own work in their room."
            })),
            "share_grant" | "share_revoke" if restricted && room_grant() => Err(ServiceError::Forbidden(
                "Only the person changes who may join their room.".into(),
            )),
            "surface_stop" | "surface_revoke" | "surface_join" | "surface_acl" | "surface_control_stop"
                if restricted => Err(ServiceError::Forbidden("Only the person controls their room and its invitations in xDive.".into())),
            "surface_list" if restricted || req.get("status_only") == Some(&Value::Bool(true)) => self.shared_surfaces(req),
            "surface_routes" if restricted => Err(ServiceError::Forbidden("Only the person chooses a server in xDive.".into())),
            "surface_share" => self.op_surface_share(state, req),
            "surface_list" => self.op_surface_list(req),
            "surface_routes" => self.op_surface_routes(req),
            "surface_stop" | "surface_revoke" => self.op_surface_stop(req),
            "surface_publish" => self.op_surface_publish(state, req, client),
            "surface_join" => self.op_surface_join(req),
            "surface_acl" => self.op_surface_acl(req),
            "surface_control_stop" => self.op_surface_control_stop(req),
            "surface_cursor_handoff" => {
                let (dedup, event) = self.record_cursor_handoff(req)?;
                Ok(json!({ "ok": true, "deduplicated": dedup, "event": event }))
            }
            "surface_cursor_handoffs" => {
                let room_id = req
                    .get("room_id")
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let after_seq = req.get("after_seq").and_then(|v| v.as_u64());
                self.list_cursor_handoffs(room_id, after_seq)
            }
            "share_grant" => self.op_share_grant(req),
            "share_revoke" => self.op_share_revoke(req),
            "share_access" => self.op_share_access(req),
            "share_list" => self.op_share_list(),
            _ => Err(ServiceError::BadRequest(format!("unknown surface op: {op}"))),
        }
    }

    fn resolve_reachability(
        &self,
        preferred_route_id: Option<&str>,
        custom_origin: Option<&str>,
        force_probe: bool,
    ) -> Result<(CachedReachabilityVerdict, bool, u64), ServiceError> {
        let now_ms = now_unix_ms().max(0) as u64;
        let cache_key = format!(
            "route={}|custom={}",
            preferred_route_id.unwrap_or(""),
            custom_origin.unwrap_or("")
        );

        let (transports, probe_fn) = {
            let g = self
                .inner
                .lock()
                .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
            if !force_probe {
                if let Some(ref cached) = g.reachability_cache {
                    if cached.cache_key == cache_key && now_ms < cached.expires_at_ms {
                        return Ok((cached.clone(), true, g.total_probes_executed));
                    }
                }
            }
            (g.share_transports.clone(), g.probe_override.clone())
        };

        let policy = transports.get("probe_policy");
        let ttl_ms = policy
            .and_then(|p| p.get("decide_once_cache_ttl_ms"))
            .and_then(|v| v.as_u64())
            .unwrap_or(300_000);
        let timeout_ms = policy
            .and_then(|p| p.get("probe_timeout_ms"))
            .and_then(|v| v.as_u64())
            .unwrap_or(4_000)
            .max(4_000);
        let negative_ttl_ms = policy
            .and_then(|p| p.get("negative_cache_ttl_ms"))
            .and_then(|v| v.as_u64())
            .unwrap_or(10_000);
        let health_path = policy
            .and_then(|p| p.get("health_path"))
            .and_then(|v| v.as_str())
            .unwrap_or("/healthz");

        let mut routes: Vec<Value> = transports
            .get("routes")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default()
            .into_iter()
            .filter(|r| {
                r.get("id").and_then(|v| v.as_str()).is_some()
                    && r.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true)
                    && !r
                        .get("auto_select_only_on_promotion")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false)
            })
            .collect();
        routes.sort_by_key(|r| r.get("priority").and_then(|v| v.as_i64()).unwrap_or(999));
        // Whoever names a server of their own means that one. When it doesn't answer, no other takes its place.
        if preferred_route_id.map(str::trim) == Some("loopback_this_mac_only") {
            routes.clear();
        } else if custom_origin.is_some_and(|own| !own.trim().is_empty()) {
            routes.retain(|r| r.get("user_editable_origin").and_then(|v| v.as_bool()).unwrap_or(false));
        }

        if let Some(pref) = preferred_route_id.map(str::trim).filter(|s| !s.is_empty() && *s != "auto") {
            routes.sort_by_key(|r| {
                if r.get("id").and_then(|v| v.as_str()) == Some(pref) {
                    (0, r.get("priority").and_then(|v| v.as_i64()).unwrap_or(999))
                } else {
                    (1, r.get("priority").and_then(|v| v.as_i64()).unwrap_or(999))
                }
            });
        }

        struct EvalRoute {
            route: Value,
            classification: OriginClassification,
            effective_scope: String,
        }

        let evaluated: Vec<EvalRoute> = routes
            .into_iter()
            .map(|route| {
                let editable = route
                    .get("user_editable_origin")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let env_val = route
                    .get("origin_env")
                    .and_then(|v| v.as_str())
                    .and_then(|k| std::env::var(k).ok())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty());
                let raw_origin = if editable {
                    custom_origin
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(String::from)
                        .or(env_val)
                        .or_else(|| route.get("origin").and_then(|v| v.as_str()).map(String::from))
                } else {
                    env_val.or_else(|| route.get("origin").and_then(|v| v.as_str()).map(String::from))
                };

                let classification = match raw_origin {
                    Some(ref u) => classify_origin_reach_scope(u),
                    None => {
                        let conf_scope = route
                            .get("reach_scope")
                            .and_then(|v| v.as_str())
                            .unwrap_or("unconfigured");
                        OriginClassification {
                            reach_scope: if conf_scope == "loopback" {
                                "loopback".to_string()
                            } else {
                                "unconfigured".to_string()
                            },
                            allowed_for_remote: false,
                            allow_default_copy_link: false,
                            normalized_origin: None,
                            hostname: None,
                            protocol: None,
                            reason: "NO_ORIGIN_CONFIGURED".to_string(),
                        }
                    }
                };
                let effective_scope = classification.reach_scope.clone();
                EvalRoute {
                    route,
                    classification,
                    effective_scope,
                }
            })
            .collect();

        let mut probes_run: u64 = 0;
        let mut probe_map: BTreeMap<String, ProbeOutcome> = BTreeMap::new();
        let mut run_probe = |route_id: &str, origin: &str| -> ProbeOutcome {
            probes_run += 1;
            let outcome = match probe_fn {
                Some(ref f) => f(origin, health_path, timeout_ms),
                None => default_health_probe(origin, health_path, timeout_ms),
            };
            probe_map.insert(route_id.to_string(), outcome.clone());
            outcome
        };

        let mut winner_idx: Option<usize> = None;

        // 1. Check global HTTPS candidates in priority order (preferred route first)
        for (idx, item) in evaluated.iter().enumerate() {
            if item.effective_scope == "global" {
                if let Some(ref origin) = item.classification.normalized_origin {
                    let rid = item.route.get("id").and_then(|v| v.as_str()).unwrap_or("route");
                    let out = run_probe(rid, origin);
                    if out.ok {
                        winner_idx = Some(idx);
                        break;
                    }
                }
            }
        }

        // 2. If no global route answered, check configured LAN candidates
        if winner_idx.is_none() {
            for (idx, item) in evaluated.iter().enumerate() {
                if item.effective_scope == "lan" {
                    if let Some(ref origin) = item.classification.normalized_origin {
                        let rid = item.route.get("id").and_then(|v| v.as_str()).unwrap_or("route");
                        let out = run_probe(rid, origin);
                        if out.ok {
                            winner_idx = Some(idx);
                            break;
                        }
                    }
                }
            }
        }

        let (route_id, route_label, route_kind, origin, reach_scope, allow_default_copy_link) =
            if let Some(idx) = winner_idx {
                let item = &evaluated[idx];
                let rid = item
                    .route
                    .get("id")
                    .and_then(|v| v.as_str())
                    .unwrap_or("custom")
                    .to_string();
                let rlabel = item
                    .route
                    .get("label")
                    .and_then(|v| v.as_str())
                    .unwrap_or(&rid)
                    .to_string();
                let rkind = item
                    .route
                    .get("kind")
                    .and_then(|v| v.as_str())
                    .unwrap_or("custom")
                    .to_string();
                let route_allow = item
                    .route
                    .get("allow_default_copy_link")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true);
                let scope_allow = transports
                    .pointer(&format!("/reach_scopes/{}/allow_default_copy_link", item.effective_scope))
                    .and_then(|v| v.as_bool())
                    .unwrap_or(item.effective_scope != "loopback");
                let allow_copy = item.effective_scope != "loopback"
                    && route_allow
                    && scope_allow
                    && item.classification.allow_default_copy_link;
                (
                    rid,
                    rlabel,
                    rkind,
                    item.classification.normalized_origin.clone(),
                    item.effective_scope.clone(),
                    allow_copy,
                )
            } else {
                // H1 Hard Loopback Refusal fallback
                (
                    "loopback_this_mac_only".to_string(),
                    "This Mac only".to_string(),
                    "loopback_only".to_string(),
                    None,
                    "loopback".to_string(),
                    false,
                )
            };

        let scope_meta = transports
            .pointer(&format!("/reach_scopes/{reach_scope}"))
            .or_else(|| transports.pointer("/reach_scopes/loopback"));
        let plain_status = scope_meta
            .and_then(|s| s.get("plain_status"))
            .and_then(|v| v.as_str())
            .unwrap_or(if reach_scope == "global" {
                "Live • Anyone with link can join"
            } else if reach_scope == "lan" {
                "Same Wi-Fi only — teammates outside your network cannot open this link"
            } else {
                "This Mac only — connect internet relay to share remotely"
            })
            .to_string();
        let primary_action = scope_meta
            .and_then(|s| s.get("primary_action"))
            .and_then(|v| v.as_str())
            .unwrap_or(if reach_scope == "global" {
                "Copy link"
            } else if reach_scope == "lan" {
                "Copy Wi-Fi link"
            } else {
                "Retry connection"
            })
            .to_string();
        let secondary_action = scope_meta
            .and_then(|s| s.get("secondary_action").or_else(|| s.get("secondary_opt_in_action")))
            .and_then(|v| v.as_str())
            .map(String::from);

        let available_routes: Vec<Value> = evaluated
            .iter()
            .map(|item| {
                let rid = item.route.get("id").and_then(|v| v.as_str()).unwrap_or("");
                json!({
                    "id": rid,
                    "label": item.route.get("label").and_then(|v| v.as_str()).unwrap_or(rid),
                    "description": item.route.get("description").and_then(|v| v.as_str()).unwrap_or(""),
                    "kind": item.route.get("kind").and_then(|v| v.as_str()).unwrap_or("custom"),
                    "priority": item.route.get("priority").and_then(|v| v.as_i64()).unwrap_or(999),
                    "configured_reach_scope": item.route.get("reach_scope").and_then(|v| v.as_str()).unwrap_or("global"),
                    "effective_reach_scope": item.effective_scope,
                    "origin": item.classification.normalized_origin,
                    "user_editable_origin": item.route.get("user_editable_origin").and_then(|v| v.as_bool()).unwrap_or(false),
                    "default_visible": item.route.get("default_visible").and_then(|v| v.as_bool()).unwrap_or(false),
                    "probe": probe_map.get(rid).map(|p| serde_json::to_value(p).unwrap_or(Value::Null)).unwrap_or(Value::Null),
                })
            })
            .collect();

        let effective_ttl_ms = if reach_scope == "loopback" {
            ttl_ms.min(negative_ttl_ms)
        } else {
            ttl_ms
        };
        let verdict = CachedReachabilityVerdict {
            cache_key,
            route_id,
            route_label,
            route_kind,
            origin,
            reach_scope: reach_scope.clone(),
            allowed_for_remote: reach_scope == "global",
            allow_default_copy_link,
            plain_status,
            primary_action,
            secondary_action,
            decided_at_ms: now_ms,
            expires_at_ms: now_ms.saturating_add(effective_ttl_ms),
            available_routes,
        };

        let mut g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        g.total_probes_executed = g.total_probes_executed.saturating_add(probes_run);
        g.reachability_cache = Some(verdict.clone());
        Ok((verdict, false, g.total_probes_executed))
    }

    fn op_surface_routes(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let preferred_route_id = req
            .get("preferred_route_id")
            .or_else(|| req.get("route_id"))
            .and_then(|v| v.as_str());
        let custom_origin = req.get("custom_origin").and_then(|v| v.as_str());
        let force_probe = req
            .get("force_probe")
            .or_else(|| req.get("retry_connection"))
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

        let (verdict, from_cache, total_probes) =
            self.resolve_reachability(preferred_route_id, custom_origin, force_probe)?;

        Ok(json!({
            "ok": true,
            "transport_id": verdict.route_id,
            "route_id": verdict.route_id,
            "route_label": verdict.route_label,
            "route_kind": verdict.route_kind,
            "origin": verdict.origin,
            "reach_scope": verdict.reach_scope,
            "allowed_for_remote": verdict.allowed_for_remote,
            "allow_default_copy_link": verdict.allow_default_copy_link,
            "plain_status": verdict.plain_status,
            "primary_action": verdict.primary_action,
            "secondary_action": verdict.secondary_action,
            "from_cache": from_cache,
            "decided_at_ms": verdict.decided_at_ms,
            "expires_at_ms": verdict.expires_at_ms,
            "total_probes_executed": total_probes,
            "available_routes": verdict.available_routes,
        }))
    }

    fn op_surface_share(
        &self,
        _state: &ServiceState,
        req: &Map<String, Value>,
    ) -> Result<Value, ServiceError> {
        let host_actor = req
            .get("host_actor")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("host")
            .to_string();
        let peer_actor = req
            .get("peer_actor")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("peer")
            .to_string();
        let peer_acl = req
            .get("peer_acl")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("draw")
            .to_string();

        let requested_room_id = req
            .get("room_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);

        let preferred_route_id = req
            .get("preferred_route_id")
            .or_else(|| req.get("route_id"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty() && *s != "auto");
        let custom_origin = req
            .get("custom_origin")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let local_only = preferred_route_id == Some("loopback_this_mac_only");
        let explicit_signal_url = req
            .get("signal_url")
            .or_else(|| req.get("public_url"))
            .and_then(|v| v.as_str())
            .map(|s| s.trim().trim_end_matches('/').to_string())
            .filter(|s| !local_only && !s.is_empty());
        // Short-lived signed pass from ethös: forwarded only to POST /rooms, never logged, stored, or echoed back.
        let room_pass = req
            .get("room_pass")
            .or_else(|| req.get("pass"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let force_probe = req
            .get("force_probe")
            .or_else(|| req.get("retry_connection"))
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let spawn_local_requested = req
            .get("spawn_local_signal")
            .and_then(|v| v.as_bool())
            .unwrap_or(false) && !local_only;

        // The relay gives passes for a day at most, and for two hours when nobody says.
        let ttl_seconds = req.get("ttl_seconds").and_then(|v| v.as_u64()).unwrap_or(MAX_SHARE_SECONDS).clamp(60, MAX_SHARE_SECONDS);
        let ends_at_ms = now_unix_ms() + ttl_seconds as i64 * 1000;

        // Tear down any previous spawned local signal server ONLY if starting a fresh local server
        // and no active rooms remain that rely on it.
        let discovery_roots = {
            let mut g = self
                .inner
                .lock()
                .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
            if spawn_local_requested && g.rooms.is_empty() {
                if let Some(mut old_child) = g.local_signal_child.take() {
                    let _ = old_child.kill();
                    let _ = old_child.wait();
                }
            }
            g.discovery_roots.clone()
        };

        let (verdict, _, _) =
            self.resolve_reachability(preferred_route_id, custom_origin, force_probe)?;

        let mut spawned_child: Option<Child> = None;
        let (mut signal_origin, mut transport_id, mut reach_scope, mut allow_default_copy_link, mut plain_status) =
            if let Some(explicit) = explicit_signal_url {
                let cls = classify_origin_reach_scope(&explicit);
                let scope = cls.reach_scope.clone();
                let allow_copy = scope != "loopback" && cls.allow_default_copy_link;
                let status_str = match scope.as_str() {
                    "global" => "Live • Anyone with link can join".to_string(),
                    "lan" => "Same Wi-Fi only — teammates outside your network cannot open this link".to_string(),
                    _ => "This Mac only — connect internet relay to share remotely".to_string(),
                };
                (
                    cls.normalized_origin.unwrap_or(explicit),
                    if scope == "global" {
                        "custom_self_hosted_relay".to_string()
                    } else if scope == "lan" {
                        "lan_local_network".to_string()
                    } else {
                        "loopback_this_mac_only".to_string()
                    },
                    if scope == "global" || scope == "lan" {
                        scope
                    } else {
                        "loopback".to_string()
                    },
                    allow_copy,
                    status_str,
                )
            } else if let Some(ref origin) = verdict.origin {
                (
                    origin.clone(),
                    verdict.route_id.clone(),
                    verdict.reach_scope.clone(),
                    verdict.allow_default_copy_link,
                    verdict.plain_status.clone(),
                )
            } else if spawn_local_requested {
                // A page on this Mac only. Browsers refuse encryption on a plain http:// address of any other machine,
                // so a link over the Wi-Fi could never open.
                match spawn_ephemeral_signal_server(&discovery_roots) {
                    Ok((child, local_url)) => {
                        spawned_child = Some(child);
                        (
                            local_url,
                            "loopback_this_mac_only".to_string(),
                            "loopback".to_string(),
                            false,
                            "This Mac only — connect internet relay to share remotely".to_string(),
                        )
                    }
                    Err(_) => (
                        String::new(),
                        "loopback_this_mac_only".to_string(),
                        "loopback".to_string(),
                        false,
                        "This Mac only — connect internet relay to share remotely".to_string(),
                    ),
                }
            } else {
                // H1 Hard Loopback Refusal — NEVER fabricate 127.0.0.1:8765/surface-signal!
                (
                    String::new(),
                    verdict.route_id.clone(),
                    "loopback".to_string(),
                    false,
                    "This Mac only — connect internet relay to share remotely".to_string(),
                )
            };

        // Zero-knowledge 256-bit E2EE root key minted locally — NEVER transmitted to any signaling server!
        let e2ee_key = random_e2ee_root_key();
        let mut room_id = requested_room_id.unwrap_or_else(|| format!("room_{}", random_hex(6)));
        let mut host_token = format!("htok_{}", random_hex(16));
        let mut peer_token = format!("ptok_{}", random_hex(16));
        let mut remote_backed = false;
        let mut host_proof = None;
        let mut host_url = String::new();
        let mut peer_join_url = String::new();

        // Mint room against the real resolved signaling server (HTTPS relay or spawned ephemeral signal_server.mjs)
        let mut room_pass_needed = false;
        if !signal_origin.is_empty() {
            let create_url = format!("{}/rooms", signal_origin.trim_end_matches('/'));
            let mut create_body = json!({
                "room_id": room_id,
                "host_actor": host_actor,
                "host_actor_kind": "person",
                "signaling_origin": signal_origin,
                "shared_visitors": true,
                "invites": [{
                    "actor_id": peer_actor,
                    "acl_mode": peer_acl,
                    "ttl_seconds": ttl_seconds,
                }],
            });
            if let Some(pass) = room_pass {
                if let Some(obj) = create_body.as_object_mut() {
                    obj.insert("pass".to_string(), Value::String(pass.to_string()));
                }
            }
            if let Ok((status, resp)) = http_json_request("POST", &create_url, None, Some(&create_body), 4_000) {
                if (200..300).contains(&status) {
                    remote_backed = true;
                    // Only where the server passes the proof on: elsewhere a friend would refuse the real host.
                    if resp["carries_person_proof"] == true {
                        host_proof = host_fingerprint(&self.person_key_file);
                    }
                    if let Some(rid) = resp.get("room_id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                        room_id = rid.to_string();
                    }
                    if let Some(ht) = resp.get("host_token").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                        host_token = ht.to_string();
                    }
                    // The relay's first host pass always lasts two hours, so ask for one that lasts as long as the share.
                    let pass_url = format!("{}/rooms/{room_id}/invite", signal_origin.trim_end_matches('/'));
                    let pass = json!({
                        "actor_id": host_actor, "actor_kind": "person", "acl_mode": "control",
                        "is_host": true, "ttl_seconds": ttl_seconds,
                    });
                    if let Ok((200..=299, made)) = http_json_request("POST", &pass_url, Some(&host_token), Some(&pass), 4_000) {
                        if let Some(token) = made.get("token").and_then(|v| v.as_str()).filter(|t| !t.is_empty()) {
                            host_token = token.to_string();
                        }
                    }
                    if let Some(pt) = resp
                        .pointer(&format!("/invites/{peer_actor}/token"))
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                    {
                        peer_token = pt.to_string();
                    }
                    let server_host_url =
                        build_fragment_join_url(&signal_origin, &room_id, &host_token, &e2ee_key, Some("host"));
                    let server_peer_url = resp
                        .pointer(&format!("/invites/{peer_actor}/join_url"))
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                        .map(|u| append_e2ee_key_to_url(u, &e2ee_key))
                        .unwrap_or_else(|| {
                            build_fragment_join_url(&signal_origin, &room_id, &peer_token, &e2ee_key, None)
                        });
                    host_url = server_host_url;
                    peer_join_url = naming_the_host(server_peer_url, host_proof.as_deref());
                } else {
                    if status == 403 && resp.get("code").and_then(|v| v.as_str()) == Some("ROOM_PASS_NEEDED") {
                        room_pass_needed = true;
                    }
                    // Fail-closed: if configured global relay failed to mint, refuse global status (H1)
                    signal_origin.clear();
                    transport_id = "loopback_this_mac_only".to_string();
                    reach_scope = "loopback".to_string();
                    allow_default_copy_link = false;
                    plain_status = "This Mac only — connect internet relay to share remotely".to_string();
                }
            } else {
                signal_origin.clear();
                transport_id = "loopback_this_mac_only".to_string();
                reach_scope = "loopback".to_string();
                allow_default_copy_link = false;
                plain_status = "This Mac only — connect internet relay to share remotely".to_string();
            }
        }

        if host_url.is_empty() {
            if !signal_origin.is_empty() {
                host_url = build_fragment_join_url(&signal_origin, &room_id, &host_token, &e2ee_key, Some("host"));
                peer_join_url = build_fragment_join_url(&signal_origin, &room_id, &peer_token, &e2ee_key, None);
            } else {
                // Offline loopback refusal: zero 127.0.0.1:8765/surface-signal sham, zero public_url!
                peer_join_url = format!("xdive-local://this-mac-only/r/{room_id}#t={peer_token}&k={e2ee_key}");
            }
        }

        let public_url: Option<String> = if allow_default_copy_link && !signal_origin.is_empty() {
            Some(peer_join_url.clone())
        } else {
            None
        };

        let ts = now_iso_utc();

        // Publish initial surfaces to remote signaling relay if remote_backed
        let mut surfaces_to_publish_remote: Vec<Value> = Vec::new();
        let (published, share_res, webrtc_cfg) = {
            let mut g = self
                .inner
                .lock()
                .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
            if spawned_child.is_some() {
                g.local_signal_child = spawned_child;
            }

            let mut invites = BTreeMap::new();
            invites.insert(
                peer_actor.clone(),
                SurfaceInvite {
                    actor_id: peer_actor.clone(),
                    acl_mode: peer_acl.clone(),
                    token_digest: format!("sha256:{}", sha256_hex(peer_token.as_bytes())),
                    join_url: peer_join_url.clone(),
                    allowed_surfaces: None,
                    created_at: ts.clone(),
                },
            );

            let roster: BTreeMap<String, String> =
                invites.iter().map(|(actor, invite)| (actor.clone(), invite.acl_mode.clone())).collect();
            let link = RoomLink { room_id: room_id.clone(), host_actor: host_actor.clone(), e2ee_key: e2ee_key.clone() };
            let bridge = RoomBridge::open(link, roster, self.owner.get().cloned().unwrap_or_default())
                .map_err(ServiceError::Internal)?;

            g.rooms.insert(
                room_id.clone(),
                SharedSurfaceRoom {
                    room_id: room_id.clone(),
                    signal_url: signal_origin.clone(),
                    transport_id: transport_id.clone(),
                    reach_scope: reach_scope.clone(),
                    allow_default_copy_link,
                    plain_status: plain_status.clone(),
                    host_actor: host_actor.clone(),
                    host_token: host_token.clone(),
                    e2ee_key: e2ee_key.clone(),
                    host_proof,
                    host_url: host_url.clone(),
                    public_url: public_url.clone(),
                    remote_backed,
                    room_pass_needed,
                    revoked: false,
                    ends_at_ms,
                    invites,
                    surfaces: BTreeMap::new(),
                    bridge: Some(bridge),
                },
            );
            g.active_room_id = Some(room_id.clone());
            // Keep `default_active_room_id` on the user's named room (e.g. "main") so
            // starting a live screen share never yanks them into an empty `room_<hex>` room.
            if !room_id.starts_with("room_") {
                g.default_active_room_id = room_id.clone();
            }

            let mut published = Vec::new();
            if let Some(arr) = req.get("surfaces").and_then(|v| v.as_array()) {
                for s in arr {
                    if let Some(obj) = s.as_object() {
                        let surf = publish_surface_locked(&mut g, obj, Some(&room_id), None)?;
                        let val = serde_json::to_value(&surf).unwrap_or(Value::Null);
                        surfaces_to_publish_remote.push(val.clone());
                        published.push(val);
                    }
                }
            }

            let target_type = req
                .get("target_type")
                .and_then(|v| v.as_str())
                .unwrap_or("surface-room");
            let caps = req
                .get("capabilities")
                .and_then(|v| v.as_array())
                .map(|a| {
                    a.iter()
                        .filter_map(|x| x.as_str().map(String::from))
                        .collect::<Vec<_>>()
                })
                .unwrap_or_else(|| resolve_preset_caps(&g.surface_policies, &peer_acl));
            let title = req
                .get("title")
                .and_then(|v| v.as_str())
                .map(String::from)
                .unwrap_or_else(|| format!("Shared surface {room_id}"));
            let until = req.get("until").and_then(|v| v.as_str()).map(String::from);

            let share_res = upsert_grant_locked(
                &mut g,
                target_type,
                &room_id,
                &[peer_actor.clone()],
                &[],
                Some(&peer_acl),
                Some(&caps),
                None,
                Some(&title),
                until.as_deref(),
                false,
            );
            let webrtc_cfg = g.surface_policies.get("webrtc").cloned().unwrap_or(Value::Null);
            (published, share_res, webrtc_cfg)
        };

        if remote_backed && !signal_origin.is_empty() {
            let surf_endpoint = format!("{}/rooms/{room_id}/surfaces", signal_origin.trim_end_matches('/'));
            for surf_val in &surfaces_to_publish_remote {
                let _ = http_json_request("POST", &surf_endpoint, Some(&host_token), Some(surf_val), 3_000);
            }
        }

        let mut invites_json = Map::new();
        invites_json.insert(
            peer_actor,
            json!({
                "token": peer_token,
                "acl_mode": peer_acl,
                "join_url": peer_join_url,
            }),
        );

        Ok(json!({
            "ok": true,
            "room_id": room_id,
            "signal_url": signal_origin,
            "public_url": public_url,
            "transport_id": transport_id,
            "route_id": transport_id,
            "reach_scope": reach_scope,
            "allow_default_copy_link": allow_default_copy_link,
            "plain_status": plain_status,
            "room_pass_needed": room_pass_needed,
            "revoked": false,
            "ends_at_ms": ends_at_ms,
            "remote_backed": remote_backed,
            "host_actor": host_actor,
            "host_token": host_token,
            "e2ee_key": e2ee_key,
            "host_url": host_url,
            "invites": Value::Object(invites_json),
            "surfaces": published,
            "available_routes": verdict.available_routes,
            "grant": share_res["grant"],
            "share": share_res,
            "webrtc": webrtc_cfg,
        }))
    }

    /// A program can see what it can draw on without getting a key or asking a server.
    pub(crate) fn shared_surfaces(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let g = self.inner.lock().map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".into()))?;
        let room = resolve_room_id_locked(&g, req).and_then(|id| g.rooms.get(&id));
        let Some(room) = room.filter(|r| !r.revoked && r.ends_at_ms > now_unix_ms()) else {
            return Ok(json!({"active":false, "surfaces":[]}));
        };
        Ok(json!({"active":true, "room_id":room.room_id, "reach_scope":room.reach_scope,
                  "surfaces":room.surfaces.values().collect::<Vec<_>>()}))
    }

    fn op_surface_list(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let preferred_route_id = req
            .get("preferred_route_id")
            .or_else(|| req.get("route_id"))
            .and_then(|v| v.as_str());
        let custom_origin = req.get("custom_origin").and_then(|v| v.as_str());
        let force_probe = req
            .get("force_probe")
            .or_else(|| req.get("retry_connection"))
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

        // Decide-Once reachability read (cached; probes at most once until TTL expiry or explicit invalidation)
        let (verdict, from_cache, total_probes) =
            self.resolve_reachability(preferred_route_id, custom_origin, force_probe)?;

        let (mut over, asked): (Vec<String>, Option<SharedSurfaceRoom>) = {
            let g = self
                .inner
                .lock()
                .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
            let over = g.rooms.values().filter(|r| r.ends_at_ms <= now_unix_ms()).map(|r| r.room_id.clone());
            (over.collect(), resolve_room_id_locked(&g, req).and_then(|id| g.rooms.get(&id).cloned()))
        };
        // The relay forgets its rooms when it restarts. A link to one is dead, so it is not handed out.
        if let Some(room) = asked.filter(|r| r.remote_backed && !over.contains(&r.room_id)
            && preferred_route_id.map(str::trim) != Some("loopback_this_mac_only")) {
            let url = format!("{}/rooms/{}/snapshot", room.signal_url.trim_end_matches('/'), room.room_id);
            if let Ok((404 | 410, _)) = http_json_request("GET", &url, Some(&room.host_token), None, 1_500) {
                over.push(room.room_id);
            }
        }
        for room_id in over {
            self.op_surface_stop(json!({ "room_id": room_id }).as_object().expect("an object"))?;
        }

        let g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        let grants = list_grants_locked(&g);
        let requested_room_id = resolve_room_id_locked(&g, req);
        let Some(ref room) = requested_room_id.as_deref().and_then(|id| g.rooms.get(id)) else {
            return Ok(json!({
                "active": false,
                "room_id": Value::Null,
                "signal_url": "",
                "public_url": Value::Null,
                "transport_id": verdict.route_id,
                "route_id": verdict.route_id,
                "reach_scope": verdict.reach_scope,
                "allow_default_copy_link": verdict.allow_default_copy_link,
                "plain_status": verdict.plain_status,
                "revoked": false,
                "from_cache": from_cache,
                "total_probes_executed": total_probes,
                "available_routes": verdict.available_routes,
                "surfaces": [],
                "invites": {},
                "grants": grants,
            }));
        };
        let mut invites_out = Map::new();
        for (k, v) in &room.invites {
            invites_out.insert(
                k.clone(),
                json!({
                    "acl_mode": v.acl_mode,
                    "join_url": v.join_url,
                }),
            );
        }
        let surfaces_out: Vec<Value> = room
            .surfaces
            .values()
            .map(|s| {
                json!({
                    "surface_id": s.surface_id,
                    "title": s.title,
                    "kind": s.kind,
                    "width": s.width,
                    "height": s.height,
                    "acl_mode": s.acl_mode,
                    "owner_actor": s.owner_actor,
                    "layer_path": s.layer_path,
                })
            })
            .collect();
        Ok(json!({
            "active": !room.revoked,
            "room_id": room.room_id,
            "signal_url": room.signal_url,
            "public_url": room.public_url,
            "transport_id": room.transport_id,
            "route_id": room.transport_id,
            "reach_scope": room.reach_scope,
            "allow_default_copy_link": room.allow_default_copy_link,
            "plain_status": room.plain_status,
            "revoked": room.revoked,
            "ends_at_ms": room.ends_at_ms,
            "remote_backed": room.remote_backed,
            "room_pass_needed": room.room_pass_needed,
            "host_url": room.host_url,
            "host_token": room.host_token,
            "e2ee_key": room.e2ee_key,
            "from_cache": from_cache,
            "total_probes_executed": total_probes,
            "available_routes": verdict.available_routes,
            "invites": Value::Object(invites_out),
            "surfaces": surfaces_out,
            "grants": grants,
        }))
    }

    fn op_surface_stop(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let (stopped_room, spawned_child, stopped_bridge) = {
            let mut g = self
                .inner
                .lock()
                .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
            let target_id = resolve_room_id_locked(&g, req);
            let mut stopped_bridge = None;
            let taken = if let Some(tid) = target_id {
                if let Some(room) = g.rooms.remove(&tid) {
                    // The bridge leaves the lock here and is stopped after it is released: stopping
                    // calls into the owner's screen, which must never run under this lock.
                    stopped_bridge = room.bridge.clone().map(|b| (room.room_id.clone(), b));
                    if g.active_room_id.as_deref() == Some(tid.as_str()) {
                        g.active_room_id = g.rooms.keys().next().cloned();
                    }
                    let grant_addr = share_grant_address("surface-room", &room.room_id);
                    if let Some(rec) = g.grants.get_mut(&grant_addr) {
                        rec.active = false;
                        rec.updated_at = now_iso_utc();
                    }
                    g.cursor_handoffs.remove(&room.room_id);
                    save_grants_locked(&g);
                    Some(room)
                } else {
                    None
                }
            } else {
                None
            };
            let child = if g.rooms.is_empty() {
                g.local_signal_child.take()
            } else {
                None
            };
            (taken, child, stopped_bridge)
        };
        if let Some((stopped_room_id, bridge)) = stopped_bridge {
            for whose in bridge.stop() {
                self.send_to_app("room.cursor.forget", json!({ "room_id": stopped_room_id, "whose": whose }));
            }
        }

        let mut relay_revoked = false;
        let mut relay_status: Option<u16> = None;
        let mut room_id_out: Value = Value::Null;

        if let Some(room) = stopped_room {
            room_id_out = Value::String(room.room_id.clone());
            // Gate H7: Call DELETE /rooms/:id on the active signaling relay (<500 ms) so future joins get 410 Gone
            if room.remote_backed && !room.signal_url.is_empty() {
                let del_url = format!("{}/rooms/{}", room.signal_url.trim_end_matches('/'), room.room_id);
                if let Ok((status, _)) =
                    http_json_request("DELETE", &del_url, Some(&room.host_token), None, 2_000)
                {
                    relay_status = Some(status);
                    relay_revoked = status == 200 || status == 410;
                }
            }
            if let Some(mut child) = spawned_child {
                let _ = child.kill();
                let _ = child.wait();
            }
            return Ok(json!({
                "ok": true,
                "stopped": true,
                "revoked": true,
                "room_id": room_id_out,
                "relay_revoked": relay_revoked,
                "relay_status": relay_status,
            }));
        }

        if let Some(mut child) = spawned_child {
            let _ = child.kill();
            let _ = child.wait();
        }

        Ok(json!({
            "ok": true,
            "stopped": false,
            "revoked": false,
            "room_id": room_id_out,
            "relay_revoked": false,
            "relay_status": Value::Null,
        }))
    }

    pub fn record_cursor_handoff(&self, req: &Map<String, Value>) -> Result<(bool, Value), ServiceError> {
        let handoff_id = req
            .get("handoff_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("handoff_id is required".to_string()))?;
        let room_id = req
            .get("room_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("room_id is required".to_string()))?;
        let from_device_id = req
            .get("from_device_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("from_device_id is required".to_string()))?;
        let to_device_id = req
            .get("to_device_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("to_device_id is required".to_string()))?;
        let from_edge = req
            .get("from_edge")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("from_edge is required".to_string()))?;
        let to_edge = req
            .get("to_edge")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("to_edge is required".to_string()))?;

        let raw_y = req
            .get("normalized_y")
            .and_then(|v| v.as_f64())
            .unwrap_or(0.5);
        if !raw_y.is_finite() {
            return Err(ServiceError::BadRequest("normalized_y must be finite".to_string()));
        }
        let normalized_y = raw_y.clamp(0.0, 1.0);

        let velocity_pt_s = req
            .get("velocity_pt_s")
            .and_then(|v| v.as_f64())
            .filter(|v| v.is_finite())
            .unwrap_or(0.0);
        let sent_mono_ms = req
            .get("sent_mono_ms")
            .and_then(|v| v.as_i64())
            .unwrap_or_else(now_unix_ms);
        let cursor_skin_id = req
            .get("cursor_skin_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);
        let peer_id = req
            .get("peer_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);

        let mut g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        let room_state = g.cursor_handoffs.entry(room_id.to_string()).or_default();

        // Deduplicate by handoff_id within the bounded room ring buffer.
        if let Some(existing) = room_state
            .ring
            .iter()
            .find(|ev| ev.handoff_id == handoff_id)
        {
            let ev_val = serde_json::to_value(existing)
                .map_err(|e| ServiceError::Internal(format!("serialize handoff: {e}")))?;
            return Ok((true, ev_val));
        }

        room_state.next_seq = room_state.next_seq.saturating_add(1);
        let ev = CursorHandoffEvent {
            seq: room_state.next_seq,
            handoff_id: handoff_id.to_string(),
            room_id: room_id.to_string(),
            from_device_id: from_device_id.to_string(),
            to_device_id: to_device_id.to_string(),
            from_edge: from_edge.to_string(),
            to_edge: to_edge.to_string(),
            normalized_y,
            velocity_pt_s,
            sent_mono_ms,
            cursor_skin_id,
            peer_id,
            received_at_ms: now_unix_ms(),
        };
        if room_state.ring.len() >= MAX_CURSOR_HANDOFFS_PER_ROOM {
            room_state.ring.pop_front();
        }
        room_state.ring.push_back(ev.clone());

        let ev_val = serde_json::to_value(&ev)
            .map_err(|e| ServiceError::Internal(format!("serialize handoff: {e}")))?;
        Ok((false, ev_val))
    }

    pub fn list_cursor_handoffs(
        &self,
        room_id: &str,
        after_seq: Option<u64>,
    ) -> Result<Value, ServiceError> {
        let clean_room = room_id.trim();
        if clean_room.is_empty() {
            return Err(ServiceError::BadRequest("room_id is required".to_string()));
        }
        let g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        let Some(room_state) = g.cursor_handoffs.get(clean_room) else {
            return Ok(json!({
                "ok": true,
                "room_id": clean_room,
                "after_seq": after_seq,
                "latest_seq": 0,
                "count": 0,
                "handoffs": [],
            }));
        };
        let min_seq = after_seq.unwrap_or(0);
        let handoffs: Vec<Value> = room_state
            .ring
            .iter()
            .filter(|ev| ev.seq > min_seq)
            .filter_map(|ev| serde_json::to_value(ev).ok())
            .collect();
        Ok(json!({
            "ok": true,
            "room_id": clean_room,
            "after_seq": after_seq,
            "latest_seq": room_state.next_seq,
            "count": handoffs.len(),
            "handoffs": handoffs,
        }))
    }

    fn op_surface_publish(
        &self,
        state: &ServiceState,
        req: &Map<String, Value>,
        ai: Option<&str>,
    ) -> Result<Value, ServiceError> {
        let (surf, remote_pub) = {
            let mut g = self
                .inner
                .lock()
                .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
            let target_room_id = resolve_room_id_locked(&g, req);
            let surf = publish_surface_locked(&mut g, req, target_room_id.as_deref(), ai)?;
            let remote_info = target_room_id
                .as_deref()
                .and_then(|id| g.rooms.get(id))
                .and_then(|r| {
                    if r.remote_backed && !r.signal_url.is_empty() {
                        Some((r.signal_url.clone(), r.room_id.clone(), r.host_token.clone()))
                    } else {
                        None
                    }
                });
            (surf, remote_info)
        };
        let surf_val = serde_json::to_value(&surf).unwrap_or(Value::Null);
        if let Some((origin, room_id, host_token)) = remote_pub {
            let endpoint = format!("{}/rooms/{room_id}/surfaces", origin.trim_end_matches('/'));
            let _ = http_json_request("POST", &endpoint, Some(&host_token), Some(&surf_val), 3_000);
        }
        // Register the surface's layer in ServiceState's space-layer hierarchy so layer filters see it.
        let mut layer_req = Map::new();
        layer_req.insert("path".to_string(), Value::String(surf.layer_path.clone()));
        layer_req.insert("name".to_string(), Value::String(surf.title.clone()));
        let _ = state.mutate_layers(&layer_req, "create");

        Ok(surf_val)
    }

    /// Tells the relay about one person in a room, as its host. A room without a relay has nobody to tell.
    fn tell_relay(&self, room_id: &str, change: Value) -> Result<(), ServiceError> {
        let g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        let Some(room) = g.rooms.get(room_id).filter(|r| r.remote_backed) else {
            return Ok(());
        };
        let url = format!("{}/rooms/{room_id}/acl", room.signal_url.trim_end_matches('/'));
        let host_token = room.host_token.clone();
        drop(g);
        match http_json_request("POST", &url, Some(&host_token), Some(&change), 4_000) {
            // Gone: the room is over, so nobody has access.
            Ok((200..=299 | 404 | 410, _)) => Ok(()),
            Ok((status, _)) => Err(ServiceError::Internal(format!("the sharing server refused the change ({status})"))),
            Err(e) => Err(ServiceError::Internal(format!("could not reach the sharing server: {e}"))),
        }
    }

    /// Changes what an invited person may do. Their link stays the same.
    /// Granting live control (`approve_control: true`) fails closed unless `biometric_verified: true` (H12).
    fn op_surface_acl(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let text = |key: &str| req.get(key).and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty());
        let (Some(actor_id), Some(acl_mode)) = (text("actor_id"), text("acl_mode")) else {
            return Err(ServiceError::BadRequest("surface_acl requires actor_id and acl_mode".to_string()));
        };
        let approve_control = req.get("approve_control").and_then(Value::as_bool);
        let biometric_verified = req.get("biometric_verified").and_then(Value::as_bool).unwrap_or(false);
        let approval_ttl_seconds = req.get("approval_ttl_seconds").and_then(Value::as_u64).unwrap_or(900);
        let surface_id = text("surface_id").map(str::to_string);
        if approve_control == Some(true) && !biometric_verified {
            return Err(ServiceError::Forbidden(
                "Granting screen control requires the person's Touch ID or system password confirmation.".to_string(),
            ));
        }
        if approve_control == Some(true) && (surface_id.is_none() || acl_mode != "control") {
            return Err(ServiceError::BadRequest("Control approval requires a shared surface".to_string()));
        }
        // A stop sent after a lost reply must wait for the approval, including its relay update.
        let _change = if approve_control.is_some() {
            Some(self.control_change.lock().unwrap_or_else(|e| e.into_inner()))
        } else {
            None
        };
        let lock = || self.inner.lock().map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()));
        let (room_id, host_actor) = {
            let g = lock()?;
            let id = resolve_room_id_locked(&g, req)
                .filter(|id| {
                    g.rooms
                        .get(id)
                        .is_some_and(|r| r.invites.contains_key(actor_id) || approve_control.is_some())
                })
                .ok_or_else(|| ServiceError::NotFound(format!("{actor_id} is not invited to this room")))?;
            let host = g.rooms.get(&id).map(|r| r.host_actor.clone()).unwrap_or_else(|| "host".to_string());
            (id, host)
        };
        let mut relay_body = json!({ "actor_id": actor_id, "acl_mode": acl_mode });
        if let Some(approve) = approve_control {
            relay_body["approve_control"] = json!(approve);
            if approve {
                relay_body["approval_ttl_seconds"] = json!(approval_ttl_seconds);
                relay_body["surface_id"] = json!(surface_id);
            }
        }
        self.tell_relay(&room_id, relay_body)?;
        let mut g = lock()?;
        let mut approval_out: Option<Value> = None;
        let mut stop_generation = None;
        if let Some(bridge) = g.rooms.get(&room_id).and_then(|r| r.bridge.clone()) {
            if approve_control == Some(true) && acl_mode == "control" {
                let (approved, generation) = bridge.approve_control(actor_id, &host_actor, surface_id.as_deref(), approval_ttl_seconds);
                stop_generation = Some(generation);
                approval_out = serde_json::to_value(approved).ok();
            } else {
                bridge.set_peer_acl(actor_id, acl_mode);
                if approve_control == Some(false) {
                    bridge.revoke_control(actor_id);
                }
            }
        }
        let caps = resolve_preset_caps(&g.surface_policies, acl_mode);
        upsert_grant_locked(
            &mut g, "surface-room", &room_id, &[actor_id.to_string()], &[], Some(acl_mode), Some(&caps), None, None, None, false,
        );
        let invite = g.rooms.get_mut(&room_id).and_then(|r| r.invites.get_mut(actor_id));
        let join_url = invite.map(|i| {
            i.acl_mode = acl_mode.to_string();
            i.join_url.clone()
        });
        Ok(json!({
            "ok": true,
            "room_id": room_id,
            "actor_id": actor_id,
            "acl_mode": acl_mode,
            "control_approval": approval_out,
            "stop_generation": stop_generation,
            "join_url": join_url,
        }))
    }

    /// Revokes guest control in memory and at the relay. An actor id limits the stop to that guest.
    fn op_surface_control_stop(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let _change = self.control_change.lock().unwrap_or_else(|e| e.into_inner());
        let actor = req.get("actor_id").and_then(Value::as_str).filter(|id| !id.is_empty());
        let lock = || self.inner.lock().map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()));
        let bridges: Vec<(String, RoomBridge)> = {
            let g = lock()?;
            if let Some(room_id) = resolve_room_id_locked(&g, req) {
                g.rooms
                    .get(&room_id)
                    .and_then(|r| r.bridge.clone().map(|b| (room_id, b)))
                    .into_iter()
                    .collect()
            } else {
                g.rooms
                    .iter()
                    .filter_map(|(id, r)| r.bridge.clone().map(|b| (id.clone(), b)))
                    .collect()
            }
        };
        let mut revoked_actors: Vec<String> = Vec::new();
        let mut latest_gen: u64 = 0;
        for (room_id, bridge) in bridges {
            let (actors, gen) = if let Some(actor) = actor {
                (vec![actor.to_string()], bridge.revoke_control(actor))
            } else {
                bridge.revoke_all_control()
            };
            latest_gen = latest_gen.max(gen);
            for actor_id in actors {
                let reply = self.tell_relay(&room_id, json!({ "actor_id": actor_id, "approve_control": false }));
                // A stop for one person can retry the relay even after the local approval is gone.
                if actor.is_some() {
                    reply?;
                }
                revoked_actors.push(actor_id);
            }
        }
        Ok(json!({ "ok": true, "revoked_actors": revoked_actors, "stop_generation": latest_gen }))
    }

    fn op_surface_join(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let actor_id = req
            .get("actor_id")
            .or_else(|| req.get("peer_actor"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("surface_join requires actor_id".to_string()))?
            .to_string();
        let acl_mode = req
            .get("acl_mode")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("draw")
            .to_string();
        let allowed_surfaces = req.get("allowed_surfaces").and_then(|v| v.as_array()).map(|arr| {
            arr.iter()
                .filter_map(|x| x.as_str().map(String::from))
                .collect::<Vec<_>>()
        });
        let ttl_seconds = req.get("ttl_seconds").and_then(|v| v.as_u64());

        let (room_id, signal_url, host_token, e2ee_key, host_proof, remote_backed, reach_scope, allow_default_copy_link) = {
            let g = self
                .inner
                .lock()
                .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
            let target_room_id = resolve_room_id_locked(&g, req);
            match target_room_id.as_deref().and_then(|id| g.rooms.get(id)) {
                Some(r) => (
                    r.room_id.clone(),
                    r.signal_url.clone(),
                    r.host_token.clone(),
                    r.e2ee_key.clone(),
                    r.host_proof.clone(),
                    r.remote_backed,
                    r.reach_scope.clone(),
                    r.allow_default_copy_link,
                ),
                None => {
                    return Err(ServiceError::BadRequest(
                        "Ask the person to open a room in xDive first.".to_string(),
                    ));
                }
            }
        };

        let mut token = format!("ptok_{}", random_hex(16));
        let mut join_url = if !signal_url.is_empty() {
            build_fragment_join_url(&signal_url, &room_id, &token, &e2ee_key, None)
        } else {
            format!("xdive-local://this-mac-only/r/{room_id}#t={token}&k={e2ee_key}")
        };

        if remote_backed && !signal_url.is_empty() {
            let invite_url = format!("{}/rooms/{room_id}/invite", signal_url.trim_end_matches('/'));
            let mut invite_body = Map::new();
            invite_body.insert("actor_id".to_string(), Value::String(actor_id.clone()));
            invite_body.insert("acl_mode".to_string(), Value::String(acl_mode.clone()));
            if let Some(ref allowed) = allowed_surfaces {
                invite_body.insert(
                    "allowed_surfaces".to_string(),
                    Value::Array(allowed.iter().cloned().map(Value::String).collect()),
                );
            }
            if let Some(ttl) = ttl_seconds {
                invite_body.insert("ttl_seconds".to_string(), Value::Number(ttl.into()));
            }
            if let Ok((status, resp)) = http_json_request(
                "POST",
                &invite_url,
                Some(&host_token),
                Some(&Value::Object(invite_body)),
                3_000,
            ) {
                if (200..300).contains(&status) {
                    if let Some(t) = resp.get("token").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                        token = t.to_string();
                    }
                    join_url = resp
                        .get("join_url")
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                        .map(|u| append_e2ee_key_to_url(u, &e2ee_key))
                        .unwrap_or_else(|| {
                            build_fragment_join_url(&signal_url, &room_id, &token, &e2ee_key, None)
                        });
                    join_url = naming_the_host(join_url, host_proof.as_deref());
                }
            }
        }

        let mut g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        let invite = SurfaceInvite {
            actor_id: actor_id.clone(),
            acl_mode: acl_mode.clone(),
            token_digest: format!("sha256:{}", sha256_hex(token.as_bytes())),
            join_url: join_url.clone(),
            allowed_surfaces,
            created_at: now_iso_utc(),
        };
        if let Some(ref mut r) = g.rooms.get_mut(&room_id) {
            // The bridge's roster is copied at open, so a later invite must reach it here too.
            if let Some(bridge) = r.bridge.clone() {
                bridge.set_peer_acl(actor_id.as_str(), invite.acl_mode.as_str());
            }
            r.invites.insert(actor_id.clone(), invite);
        }

        let target_type = req
            .get("target_type")
            .and_then(|v| v.as_str())
            .unwrap_or("surface-room");
        let caps = req
            .get("capabilities")
            .and_then(|v| v.as_array())
            .map(|a| {
                a.iter()
                    .filter_map(|x| x.as_str().map(String::from))
                    .collect::<Vec<_>>()
            })
            .unwrap_or_else(|| resolve_preset_caps(&g.surface_policies, &acl_mode));
        let until = req.get("until").and_then(|v| v.as_str());
        let grant_res = upsert_grant_locked(
            &mut g,
            target_type,
            &room_id,
            &[actor_id.clone()],
            &[],
            Some(&acl_mode),
            Some(&caps),
            None,
            None,
            until,
            false,
        );

        Ok(json!({
            "ok": true,
            "room_id": room_id,
            "actor_id": actor_id,
            "acl_mode": acl_mode,
            "token": token,
            "join_url": join_url,
            "reach_scope": reach_scope,
            "allow_default_copy_link": allow_default_copy_link,
            "grant": grant_res["grant"],
        }))
    }

    /// Resolve room coordinates and permissions before asking the same pen as a local drawing.
    pub(crate) fn mark_on_surface(&self, hub: &crate::computer_rpc::ComputerRpcHub, req: &Map<String, Value>, actor_id: &str, client: &str) -> Result<Value, ServiceError> {
        let draw_kind = req.get("kind").and_then(Value::as_str).unwrap_or("circle");
        if !matches!(draw_kind, "circle" | "box" | "line" | "arrow" | "label" | "erase") {
            return Err(ServiceError::BadRequest("Choose circle, box, line, arrow, label or erase on a shared surface.".into()));
        }
        let (surface, room_id, bridge) = {
            let g = self
                .inner
                .lock()
                .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
            let target_room_id = resolve_room_id_locked(&g, req);
            let Some(ref room) = target_room_id.as_deref().and_then(|id| g.rooms.get(id)) else {
                return Err(ServiceError::BadRequest(
                    "Ask the person to open a room in xDive first.".to_string(),
                ));
            };
            if room.revoked || room.ends_at_ms <= now_unix_ms() {
                return Err(ServiceError::Forbidden("This share has ended.".into()));
            }
            let surf = req.get("surface_id").and_then(Value::as_str).and_then(|id| room.surfaces.get(id)).cloned();
            let Some(surf) = surf else {
                return Err(ServiceError::BadRequest(
                    "Give a published surface_id.".to_string(),
                ));
            };
            (surf, room.room_id.clone(), room.bridge.clone())
        };
        let Some(bridge) = bridge else {
            return Err(ServiceError::BadRequest(
                "Ask the person to open a room in xDive first.".to_string(),
            ));
        };

        if bridge.is_friend(actor_id) {
            return Err(ServiceError::Forbidden("A guest cannot draw as the owner.".into()));
        }
        // Normalized (u, v) on the shared screen. Not clamped for the room: a point off the screen is never sent.
        let raw_u = req.get("u").or_else(|| req.get("x_norm")).and_then(|v| v.as_f64()).unwrap_or(0.5);
        let raw_v = req.get("v").or_else(|| req.get("y_norm")).and_then(|v| v.as_f64()).unwrap_or(0.5);
        let u = raw_u.clamp(0.0, 1.0);
        let v = raw_v.clamp(0.0, 1.0);
        let px = req.get("x").and_then(|val| val.as_f64()).unwrap_or_else(|| (u * surface.width).round());
        let py = req.get("y").and_then(|val| val.as_f64()).unwrap_or_else(|| (v * surface.height).round());
        let num = |key: &str, default: f64| req.get(key).and_then(|x| x.as_f64()).unwrap_or(default);

        let mut event = json!({
            "kind": draw_kind,
            "surface_id": surface.surface_id,
            "actor_id": actor_id,
            "actor_kind": "ai",
            "display_name": actor_id,
            "width": num("width", 4.0).clamp(0.5, 128.0),
            "u": raw_u,
            "v": raw_v,
        });
        if let Some(obj) = event.as_object_mut() {
            match draw_kind {
                "circle" => {
                    obj.insert("radius_norm".into(), json!(num("radius", 28.0) / surface.width.min(surface.height).max(1.0)));
                }
                "box" => {
                    obj.insert("w_norm".into(), json!(num("box_width", 120.0) / surface.width.max(1.0)));
                    obj.insert("h_norm".into(), json!(num("height", 80.0) / surface.height.max(1.0)));
                }
                "arrow" | "line" => {
                    obj.insert("u1".into(), json!(raw_u));
                    obj.insert("v1".into(), json!(raw_v));
                    obj.insert("u2".into(), json!(num("u2", (raw_u + 0.1).min(1.0))));
                    obj.insert("v2".into(), json!(num("v2", (raw_v + 0.1).min(1.0))));
                }
                "label" => {
                    let text = req.get("text").or_else(|| req.get("label")).and_then(|v| v.as_str()).unwrap_or("note");
                    obj.insert("text".into(), json!(text));
                }
                _ => {}
            }
        }

        let named = req.get("item_id").and_then(Value::as_str).filter(|s| !s.is_empty());
        if draw_kind == "erase" && named.is_none() {
            return Err(ServiceError::BadRequest("Give the item_id of your drawing.".into()));
        }
        let id = named.map(str::to_owned).unwrap_or_else(|| random_hex(10));
        event["item_id"] = json!(id);
        if let Some(color) = req.get("color").and_then(Value::as_str) {
            if color.len() != 7 || !color.starts_with('#') || !color[1..].bytes().all(|c| c.is_ascii_hexdigit()) {
                return Err(ServiceError::BadRequest("Give color as six hex digits after #.".into()));
            }
            event["color"] = json!(color);
        }
        let (item, outbound) = bridge.prepare_local(&event, &surface.acl_mode, false).map_err(|e| {
            if e.acl_code.starts_with("ACL_") { ServiceError::Forbidden(e.message) } else { ServiceError::BadRequest(e.message) }
        })?;
        if outbound.is_none() || item.item_id != id {
            return Err(ServiceError::BadRequest("Check the item ID, layer visibility and surface bounds.".into()));
        }
        let base = format!("room-{}-{}-{}-{}", hex_encode(room_id.as_bytes()), hex_encode(surface.surface_id.as_bytes()), hex_encode(actor_id.as_bytes()), id);
        let slot = (room_id.to_owned(), surface.surface_id.clone(), actor_id.to_owned(), id.clone());
        let key = if item.kind == "erase" {
            self.inner
                .lock()
                .ok()
                .and_then(|g| g.room_mark_keys.get(&slot).cloned())
                .unwrap_or_else(|| base.clone())
        } else {
            let seq = self.inner.lock().map(|mut g| {
                g.room_mark_seq = g.room_mark_seq.saturating_add(1);
                g.room_mark_seq
            }).unwrap_or(1);
            format!("{base}-{seq}")
        };
        hub.show_room_mark(client, actor_id, &key, &item.kind, item.mapped.as_ref().unwrap_or(&event))?;
        if let Ok(mut g) = self.inner.lock() {
            if item.kind == "erase" {
                g.room_mark_keys.remove(&slot);
            } else {
                g.room_mark_keys.insert(slot, key);
            }
        }
        let report = self.room_item_local(&json!({"room_id":room_id, "origin":"owner", "event":event}))?;
        Ok(json!({
            "ok": true, "room_id": room_id, "surface_id": surface.surface_id, "item_id": id,
            "sent": report["sent"], "kind": item.kind,
            "pixel_coords": { "x": px, "y": py, "u": u, "v": v },
        }))
    }

    fn op_share_grant(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let mut g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        let target_type = req
            .get("target_type")
            .or_else(|| req.get("scope"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("screen")
            .to_string();
        let target_id = req
            .get("target_id")
            .or_else(|| req.get("surface_id"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .or_else(|| g.active_room_id.clone().or_else(|| g.rooms.keys().next().cloned()))
            .unwrap_or_else(|| "primary".to_string());

        let mut actor_ids: Vec<String> = req
            .get("actor_ids")
            .and_then(|v| v.as_array())
            .map(|a| {
                a.iter()
                    .filter_map(|x| x.as_str().map(|s| s.trim().to_string()))
                    .filter(|s| !s.is_empty())
                    .collect()
            })
            .unwrap_or_default();
        if actor_ids.is_empty() {
            if let Some(single) = req
                .get("actor_id")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                actor_ids.push(single.to_string());
            }
        }
        let group_ids: Vec<String> = req
            .get("group_ids")
            .and_then(|v| v.as_array())
            .map(|a| {
                a.iter()
                    .filter_map(|x| x.as_str().map(|s| s.trim().to_string()))
                    .filter(|s| !s.is_empty())
                    .collect()
            })
            .unwrap_or_default();

        let preset = req.get("preset").and_then(|v| v.as_str());
        let capabilities = req.get("capabilities").and_then(|v| v.as_array()).map(|a| {
            a.iter()
                .filter_map(|x| x.as_str().map(String::from))
                .collect::<Vec<_>>()
        });
        let actor_caps = req
            .get("actor_capabilities")
            .and_then(|v| v.as_object())
            .map(|m| {
                m.iter()
                    .map(|(k, v)| {
                        let list = v
                            .as_array()
                            .map(|arr| {
                                arr.iter()
                                    .filter_map(|x| x.as_str().map(String::from))
                                    .collect()
                            })
                            .unwrap_or_default();
                        (k.clone(), list)
                    })
                    .collect::<BTreeMap<String, Vec<String>>>()
            });
        let title = req.get("title").and_then(|v| v.as_str());
        let until = req.get("until").and_then(|v| v.as_str());
        let link = req.get("link").and_then(|v| v.as_bool()).unwrap_or(false);

        Ok(upsert_grant_locked(
            &mut g,
            &target_type,
            &target_id,
            &actor_ids,
            &group_ids,
            preset,
            capabilities.as_deref(),
            actor_caps.as_ref(),
            title,
            until,
            link,
        ))
    }

    fn op_share_revoke(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        // A person in a shared room loses their link first; if that fails, nothing else pretends it worked.
        let in_room = req.get("target_type").and_then(|v| v.as_str()) == Some("surface-room");
        let person = req.get("actor_id").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty());
        if let Some(person) = person.filter(|_| in_room) {
            let lock = || self.inner.lock().map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()));
            let room_id = {
                let named = req.get("target_id").and_then(|v| v.as_str()).filter(|id| !id.trim().is_empty());
                named.map(String::from).or(resolve_room_id_locked(&*lock()?, req))
            };
            if let Some(room_id) = room_id {
                let bridge = lock()?.rooms.get_mut(&room_id).and_then(|room| {
                    room.invites.remove(person);
                    room.bridge.clone()
                });
                // The person's items leave this Mac even if the relay cannot be told.
                if let Some(bridge) = bridge {
                    bridge.remove_actor(person);
                    self.send_to_app("room.cursor.forget", json!({ "room_id": room_id, "whose": person }));
                }
                self.tell_relay(&room_id, json!({ "actor_id": person, "revoke": true }))?;
            }
        }

        let mut g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        let grant_addr = req
            .get("grant")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| {
                let tt = req
                    .get("target_type")
                    .or_else(|| req.get("scope"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("screen");
                let tid = req
                    .get("target_id")
                    .or_else(|| req.get("surface_id"))
                    .and_then(|v| v.as_str())
                    .map(String::from)
                    .or_else(|| g.active_room_id.clone().or_else(|| g.rooms.keys().next().cloned()))
                    .unwrap_or_else(|| "primary".to_string());
                share_grant_address(tt, &tid)
            });

        let actor_id = req
            .get("actor_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());

        let mut revoked = false;
        if let Some(rec) = g.grants.get_mut(&grant_addr) {
            if let Some(aid) = actor_id {
                let prev_len = rec.principals.len();
                rec.principals.retain(|p| p != aid);
                rec.actor_capabilities.remove(aid);
                revoked = rec.principals.len() != prev_len;
                if rec.principals.is_empty() && rec.link_key_digest.is_none() {
                    rec.active = false;
                }
            } else {
                rec.active = false;
                rec.principals.clear();
                rec.actor_capabilities.clear();
                rec.link_key_digest = None;
                revoked = true;
            }
            rec.updated_at = now_iso_utc();
            save_grants_locked(&g);
        }

        Ok(json!({
            "ok": true,
            "grant": grant_addr,
            "revoked": revoked,
            "actor_id": actor_id,
        }))
    }

    fn op_share_access(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let grant_addr = req
            .get("grant")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("share_access requires grant".to_string()))?;
        let g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        if let Some(rec) = g.grants.get(grant_addr) {
            Ok(grant_record_to_access_json(rec))
        } else {
            Ok(json!({
                "ok": true,
                "grant": grant_addr,
                "active": false,
                "principals": [],
                "actor_capabilities": {},
            }))
        }
    }

    fn op_share_list(&self) -> Result<Value, ServiceError> {
        let g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        Ok(json!({
            "grants": list_grants_locked(&g),
        }))
    }

    /// The room the person is in. A running share has an address of its own (`room_<hex>`): nobody is in that one, and no
    /// list shows it.
    pub fn active_room_id(&self) -> String {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).default_active_room_id.clone()
    }

    /// As while somebody shares a screen: the share has a room of its own.
    #[cfg(test)]
    pub(crate) fn shares_in(&self, room: &str) {
        self.inner.lock().unwrap().active_room_id = Some(room.to_string());
    }

    pub fn list_rooms(&self) -> (String, Vec<Value>) {
        let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let active_id = g.default_active_room_id.clone();
        let mut by_id: BTreeMap<String, (String, bool)> = BTreeMap::new();
        by_id.insert("main".to_string(), ("Main".to_string(), false));
        for (id, meta) in &g.party.rooms {
            let name = meta
                .get("name")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(id.as_str())
                .to_string();
            by_id.insert(id.clone(), (name, false));
        }
        let mut any_auto_share_active = false;
        for (id, room) in &g.rooms {
            if id.starts_with("room_") && !by_id.contains_key(id) {
                if !room.revoked {
                    any_auto_share_active = true;
                }
                continue;
            }
            let existing_name = by_id
                .get(id)
                .map(|(n, _)| n.clone())
                .unwrap_or_else(|| id.clone());
            by_id.insert(id.clone(), (existing_name, !room.revoked));
        }
        if any_auto_share_active {
            if let Some(main_entry) = by_id.get_mut("main") {
                main_entry.1 = true;
            }
        }
        let rooms = by_id
            .into_iter()
            .map(|(id, (name, shared))| {
                json!({
                    "id": id,
                    "name": name,
                    "peer_count": 0,
                    "shared": shared,
                })
            })
            .collect();
        (active_id, rooms)
    }

    pub fn create_or_activate_room(
        &self,
        requested_id: Option<&str>,
        name: &str,
        activate: bool,
    ) -> Result<(String, Value), ServiceError> {
        let trimmed_name = name.trim();
        let id = requested_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| {
                let slug: String = trimmed_name
                    .to_ascii_lowercase()
                    .chars()
                    .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
                    .collect::<String>()
                    .trim_matches('-')
                    .to_string();
                if slug.is_empty() {
                    format!("room_{}", random_hex(4))
                } else {
                    slug
                }
            });
        let display_name = if trimmed_name.is_empty() {
            id.clone()
        } else {
            trimmed_name.to_string()
        };
        let mut g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        let ts = now_iso_utc();
        g.party.rooms.insert(
            id.clone(),
            json!({
                "id": id,
                "name": display_name,
                "updated_at": ts,
            }),
        );
        if activate {
            g.default_active_room_id = id.clone();
            if g.rooms.contains_key(&id) {
                g.active_room_id = Some(id.clone());
            } else {
                g.active_room_id = None;
            }
        }
        save_party_locked(&g);
        Ok((g.default_active_room_id.clone(), json!({ "id": id, "name": display_name })))
    }

    // ------------------------------------------------------------------ Party / Roster / Drop Ops

    pub fn dispatch_party_or_drop_op(
        &self,
        state: &ServiceState,
        op: &str,
        req: &Map<String, Value>,
        client: Option<&str>,
    ) -> Result<Value, ServiceError> {
        match op {
            "party_status" => self.op_party_status(req),
            "party_set_mode" => self.op_party_set_mode(req, client, crate::grants::resolve_user_session(state, client).may(crate::grants::Grant::ManageRoom)),
            "party_knock" => {
                let reply = self.op_party_knock(req, client)?;
                if reply["knock"]["status"] == "pending" {
                    ask_owner(state, &reply["knock"])?;
                    announce_to_owner(state, "party:knock", &reply["knock"]);
                }
                Ok(reply)
            }
            "party_respond" => {
                let reply = self.op_party_respond(req, client, crate::grants::resolve_user_session(state, client).may(crate::grants::Grant::ManageRoom))?;
                // Answered without the owner's card, so the card goes too.
                if let Some(knock_id) = reply["knock"]["knock_id"].as_str() {
                    let _ = state.delete_decision(knock_id);
                }
                Ok(reply)
            }
            "roster_list" => self.op_roster_list(req),
            "roster_upsert" => self.op_roster_upsert(req, client),
            "roster_presence" => self.op_roster_presence(req, client),
            "drop_send" => {
                let reply = self.op_drop_send(state, req, client)?;
                announce_to_owner(state, "drop:arrived", &reply["drop"]);
                Ok(reply)
            }
            "drop_list" => self.op_drop_list(req, client),
            "drop_ack" => self.op_drop_ack(state, req, client),
            _ => Err(ServiceError::BadRequest(format!(
                "unsupported party/drop op: {op}"
            ))),
        }
    }

    fn op_party_status(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        let actor_id = req
            .get("actor_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let sched = req.get("schedule_availability");

        if let Some(aid) = actor_id {
            let (configured, effective, policy, updated_at) =
                resolve_actor_posture_locked(&g, aid, sched);
            let pending_knocks: Vec<Value> = g
                .party
                .knocks
                .values()
                .filter(|k| {
                    k.get("to_actor_id").and_then(|v| v.as_str()) == Some(aid)
                        && k.get("status").and_then(|v| v.as_str()) == Some("pending")
                })
                .cloned()
                .collect();
            return Ok(json!({
                "ok": true,
                "actor_id": aid,
                "configured_posture": configured,
                "posture": configured,
                "effective_posture": effective,
                "policy": policy,
                "pending_knocks": pending_knocks,
                "updated_at": updated_at,
                "roster_count": g.party.roster.len(),
            }));
        }

        let rooms: Vec<Value> = g.party.rooms.values().cloned().collect();
        let pending_knocks: Vec<Value> = g
            .party
            .knocks
            .values()
            .filter(|k| k.get("status").and_then(|v| v.as_str()) == Some("pending"))
            .cloned()
            .collect();
        Ok(json!({
            "ok": true,
            "rooms": rooms,
            "pending_knocks": pending_knocks,
            "roster_count": g.party.roster.len(),
            "grants_count": g.party.grants.len(),
        }))
    }

    fn op_party_set_mode(
        &self,
        req: &Map<String, Value>,
        client: Option<&str>,
        manages_room: bool,
    ) -> Result<Value, ServiceError> {
        let actor_id = req
            .get("actor_id")
            .and_then(|v| v.as_str())
            .or(client)
            .unwrap_or("actor:local")
            .trim()
            .to_string();
        if actor_id.is_empty() {
            return Err(ServiceError::BadRequest("actor_id is required".to_string()));
        }
        let raw_posture = req
            .get("posture")
            .or_else(|| req.get("mode"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("posture is required".to_string()))?;

        let mut g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        let configured = normalize_posture_token(&g.party_policies, raw_posture);
        if let Some(rows) = g.party_policies["postures"].as_object().filter(|rows| !rows.contains_key(&configured)) {
            let words = rows.keys().map(String::as_str).collect::<Vec<_>>().join(", ");
            return Err(ServiceError::BadRequest(format!("there is no mode \"{raw_posture}\": use one of {words}")));
        }
        if configured == "open" && !may_open_room(&actor_id, client, manages_room) {
            return Err(ServiceError::Forbidden(ONLY_THE_OWNER_OPENS.to_string()));
        }
        let sched = req.get("schedule_availability").cloned();
        let ts = req
            .get("now")
            .and_then(|v| v.as_str())
            .map(String::from)
            .unwrap_or_else(now_iso_utc);

        let record = json!({
            "actor_id": actor_id,
            "posture": configured,
            "schedule_availability": sched,
            "updated_at": ts,
        });
        g.party.rooms.insert(actor_id.clone(), record);
        let (_, effective, policy, _) = resolve_actor_posture_locked(&g, &actor_id, None);
        if let Some(Value::Object(roster_row)) = g.party.roster.get_mut(&actor_id) {
            roster_row.insert("posture".to_string(), Value::String(configured.clone()));
            roster_row.insert(
                "effective_posture".to_string(),
                Value::String(effective.clone()),
            );
            roster_row.insert("updated_at".to_string(), Value::String(ts.clone()));
        }
        save_party_locked(&g);

        Ok(json!({
            "ok": true,
            "actor_id": actor_id,
            "configured_posture": configured,
            "posture": configured,
            "schedule_availability": sched,
            "effective_posture": effective,
            "policy": policy,
            "updated_at": ts,
        }))
    }

    fn op_party_knock(
        &self,
        req: &Map<String, Value>,
        client: Option<&str>,
    ) -> Result<Value, ServiceError> {
        let from_actor = req
            .get("from_actor_id")
            .and_then(|v| v.as_str())
            .or(client)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("from_actor_id is required".to_string()))?
            .to_string();
        let to_actor = req
            .get("to_actor_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("to_actor_id is required".to_string()))?
            .to_string();
        let note = req
            .get("note")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let grant_scope = req
            .get("grant_scope")
            .and_then(|v| v.as_str())
            .map(String::from);
        let ts = req
            .get("now")
            .and_then(|v| v.as_str())
            .map(String::from)
            .unwrap_or_else(now_iso_utc);

        let mut g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;

        let (_, effective, policy, _) =
            resolve_actor_posture_locked(&g, &to_actor, req.get("schedule_availability"));
        let allow_knock = policy
            .get("allow_knock")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        let auto_join = policy
            .get("auto_join_with_grant")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let offer_inbox = policy
            .get("offer_inbox")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);

        let knock_id = format!("knock:{}", random_hex(6));
        let (has_grant, grant_ref) =
            has_valid_party_or_share_grant_locked(&g, &from_actor, &to_actor, req.get("grant"));

        let (status, reason, room_session_id) = if !allow_knock {
            let msg = policy
                .get("refusal_message")
                .and_then(|v| v.as_str())
                .unwrap_or("Recipient is unavailable; please leave an inbox drop instead.")
                .to_string();
            ("refused", msg, None)
        } else if auto_join && has_grant {
            let sid = format!("psess:{}", random_hex(6));
            g.party
                .sessions
                .entry(to_actor.clone())
                .or_default()
                .insert(
                    from_actor.clone(),
                    json!({
                        "session_id": sid,
                        "peer_actor_id": from_actor,
                        "opened_at": ts,
                        "grant_ref": grant_ref,
                    }),
                );
            ("accepted", "auto_joined_open_room_with_grant".to_string(), Some(sid))
        } else {
            ("pending", "awaiting_recipient_response".to_string(), None)
        };

        let knock = json!({
            "knock_id": knock_id,
            "from_actor_id": from_actor,
            "to_actor_id": to_actor,
            "note": note,
            "status": status,
            "effective_posture": effective,
            "grant_scope": grant_scope,
            "grant_ref": grant_ref,
            "inbox_available": offer_inbox,
            "reason": reason,
            "created_at": ts,
            "updated_at": ts,
            "expires_at": Value::Null,
            "made_by": from_actor,
            "asked_by": client,
            "responded_by": Value::Null,
            "room_session_id": room_session_id,
        });
        g.party.knocks.insert(knock_id, knock.clone());
        save_party_locked(&g);

        Ok(json!({
            "ok": true,
            "knock": knock,
        }))
    }

    /// The owner's answer from the card of `ask_owner`.
    pub(crate) fn answer_knock(&self, knock_id: &str, accept: bool) -> Result<Value, ServiceError> {
        let req = json!({ "knock_id": knock_id, "accept": accept, "responded_by": OWNER });
        self.op_party_respond(req.as_object().expect("an object"), None, true)
    }

    fn op_party_respond(
        &self,
        req: &Map<String, Value>,
        client: Option<&str>,
        manages_room: bool,
    ) -> Result<Value, ServiceError> {
        let knock_id = req
            .get("knock_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("knock_id is required".to_string()))?;
        let accept = req.get("accept").and_then(|v| v.as_bool()).unwrap_or(false);
        let grant_scope = req
            .get("grant_scope")
            .and_then(|v| v.as_str())
            .unwrap_or("view_draw")
            .to_string();
        let responded_by = req
            .get("responded_by")
            .and_then(|v| v.as_str())
            .or(client)
            .map(String::from);
        let ts = req
            .get("now")
            .and_then(|v| v.as_str())
            .map(String::from)
            .unwrap_or_else(now_iso_utc);

        let mut g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        let Some(mut knock) = g.party.knocks.get(knock_id).cloned() else {
            return Err(ServiceError::NotFound(format!("unknown knock_id: {knock_id}")));
        };
        let from_actor = knock
            .get("from_actor_id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let to_actor = knock
            .get("to_actor_id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let responder = responded_by.unwrap_or_else(|| to_actor.clone());
        let knocker = [Some(from_actor.as_str()), knock["asked_by"].as_str()];
        if knocker.contains(&Some(responder.as_str())) || (client.is_some() && knocker.contains(&client)) {
            return Err(ServiceError::Forbidden("a knock is answered by the one it was for".to_string()));
        }
        if accept && !may_open_room(&to_actor, client, manages_room) {
            return Err(ServiceError::Forbidden(ONLY_THE_OWNER_OPENS.to_string()));
        }

        if let Some(obj) = knock.as_object_mut() {
            obj.insert(
                "status".to_string(),
                Value::String(if accept { "accepted" } else { "declined" }.to_string()),
            );
            obj.insert("responded_by".to_string(), Value::String(responder.clone()));
            obj.insert("updated_at".to_string(), Value::String(ts.clone()));
            if accept {
                let grant_ref = format!("pgrant:{to_actor}<-{from_actor}");
                let sid = format!("psess:{}", random_hex(6));
                let caps = resolve_grant_scope_caps(&g.party_policies, &grant_scope);
                g.party.grants.insert(
                    format!("{to_actor}<-{from_actor}"),
                    json!({
                        "grant_ref": grant_ref,
                        "owner_actor_id": to_actor,
                        "peer_actor_id": from_actor,
                        "grant_scope": grant_scope,
                        "capabilities": caps,
                        "active": true,
                        "made_by": responder,
                        "created_at": ts,
                    }),
                );
                g.party
                    .sessions
                    .entry(to_actor.clone())
                    .or_default()
                    .insert(
                        from_actor.clone(),
                        json!({
                            "session_id": sid,
                            "peer_actor_id": from_actor,
                            "opened_at": ts,
                            "grant_ref": grant_ref,
                        }),
                    );
                obj.insert("grant_scope".to_string(), Value::String(grant_scope));
                obj.insert("grant_ref".to_string(), Value::String(grant_ref));
                obj.insert("room_session_id".to_string(), Value::String(sid));
                obj.insert("reason".to_string(), Value::String("accepted".to_string()));
            } else {
                obj.insert("reason".to_string(), Value::String("declined".to_string()));
            }
        }
        g.party.knocks.insert(knock_id.to_string(), knock.clone());
        save_party_locked(&g);

        Ok(json!({
            "ok": true,
            "knock": knock,
        }))
    }

    fn op_roster_list(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        let kind_filter = req
            .get("actor_kind")
            .or_else(|| req.get("filter_kind"))
            .or_else(|| req.get("kind"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let rel_filter = req
            .get("relationship")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let status_filter = req
            .get("status")
            .or_else(|| req.get("presence_status"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let online_only = req
            .get("online_only")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let tag_filter = req
            .get("tag")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());

        let mut entries: Vec<Value> = Vec::new();
        for row in g.party.roster.values() {
            if let Some(kf) = kind_filter {
                if row.get("kind").and_then(|v| v.as_str()) != Some(kf) {
                    continue;
                }
            }
            if let Some(rf) = rel_filter {
                if row.get("relationship").and_then(|v| v.as_str()) != Some(rf) {
                    continue;
                }
            }
            if let Some(sf) = status_filter {
                if row.get("presence_status").and_then(|v| v.as_str()) != Some(sf) {
                    continue;
                }
            }
            if online_only && row.get("online").and_then(|v| v.as_bool()) != Some(true) {
                continue;
            }
            if let Some(tf) = tag_filter {
                let has_tag = row
                    .get("tags")
                    .and_then(|v| v.as_array())
                    .map(|arr| arr.iter().any(|t| t.as_str() == Some(tf)))
                    .unwrap_or(false);
                if !has_tag {
                    continue;
                }
            }
            entries.push(row.clone());
        }
        let count = entries.len();
        Ok(json!({
            "ok": true,
            "roster": entries,
            "count": count,
        }))
    }

    fn op_roster_upsert(
        &self,
        req: &Map<String, Value>,
        client: Option<&str>,
    ) -> Result<Value, ServiceError> {
        let actor_id = req
            .get("actor_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("actor_id is required".to_string()))?
            .to_string();
        let ts = req
            .get("now")
            .and_then(|v| v.as_str())
            .map(String::from)
            .unwrap_or_else(now_iso_utc);

        let mut g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        let mut row = g
            .party
            .roster
            .get(&actor_id)
            .and_then(|v| v.as_object())
            .cloned()
            .unwrap_or_default();

        row.insert("actor_id".to_string(), Value::String(actor_id.clone()));
        let display_name = req
            .get("display_name")
            .and_then(|v| v.as_str())
            .map(String::from)
            .or_else(|| row.get("display_name").and_then(|v| v.as_str()).map(String::from))
            .unwrap_or_else(|| actor_id.clone());
        row.insert("display_name".to_string(), Value::String(display_name));

        let actor_kind = req
            .get("actor_kind")
            .or_else(|| req.get("kind"))
            .and_then(|v| v.as_str())
            .map(String::from)
            .or_else(|| row.get("kind").and_then(|v| v.as_str()).map(String::from))
            .unwrap_or_else(|| "actor".to_string());
        row.insert("kind".to_string(), Value::String(actor_kind));

        if let Some(rel) = req.get("relationship").and_then(|v| v.as_str()) {
            row.insert("relationship".to_string(), Value::String(rel.to_string()));
        }
        let presence = req
            .get("presence_status")
            .or_else(|| req.get("status"))
            .and_then(|v| v.as_str())
            .map(String::from)
            .or_else(|| {
                row.get("presence_status")
                    .and_then(|v| v.as_str())
                    .map(String::from)
            })
            .unwrap_or_else(|| "online".to_string());
        let is_online = g
            .party_policies
            .get("presence_statuses")
            .and_then(|m| m.get(&presence))
            .and_then(|r| r.get("online"))
            .and_then(|v| v.as_bool())
            .unwrap_or(presence != "offline");
        row.insert("presence_status".to_string(), Value::String(presence));
        row.insert("online".to_string(), Value::Bool(is_online));

        if let Some(act) = req.get("activity").and_then(|v| v.as_str()) {
            row.insert("activity".to_string(), Value::String(act.to_string()));
        }
        let posture = req
            .get("posture")
            .or_else(|| req.get("mode"))
            .and_then(|v| v.as_str())
            .map(|p| normalize_posture_token(&g.party_policies, p))
            .or_else(|| row.get("posture").and_then(|v| v.as_str()).map(String::from))
            .unwrap_or_else(|| "knock".to_string());
        let effective = resolve_effective_posture(
            &g.party_policies,
            &posture,
            req.get("schedule_availability"),
        );
        row.insert("posture".to_string(), Value::String(posture));
        row.insert("effective_posture".to_string(), Value::String(effective));

        if let Some(tags) = req.get("tags") {
            row.insert("tags".to_string(), tags.clone());
        } else if !row.contains_key("tags") {
            row.insert("tags".to_string(), Value::Array(Vec::new()));
        }
        if let Some(meta) = req.get("metadata") {
            row.insert("metadata".to_string(), meta.clone());
        }
        if let Some(sl) = req.get("share_link") {
            row.insert("share_link".to_string(), sl.clone());
        }
        let made_by = req
            .get("made_by")
            .and_then(|v| v.as_str())
            .or(client)
            .unwrap_or("actor:local")
            .to_string();
        row.insert("made_by".to_string(), Value::String(made_by));
        row.insert("updated_at".to_string(), Value::String(ts));

        let entry = Value::Object(row);
        g.party.roster.insert(actor_id, entry.clone());
        save_party_locked(&g);

        Ok(json!({
            "ok": true,
            "entry": entry,
        }))
    }

    fn op_roster_presence(
        &self,
        req: &Map<String, Value>,
        client: Option<&str>,
    ) -> Result<Value, ServiceError> {
        let mut up = req.clone();
        if !up.contains_key("actor_id") {
            if let Some(c) = client {
                up.insert("actor_id".to_string(), Value::String(c.to_string()));
            }
        }
        if !up.contains_key("presence_status") && !up.contains_key("status") {
            up.insert(
                "presence_status".to_string(),
                Value::String("online".to_string()),
            );
        }
        self.op_roster_upsert(&up, client)
    }

    fn op_drop_send(
        &self,
        state: &ServiceState,
        req: &Map<String, Value>,
        client: Option<&str>,
    ) -> Result<Value, ServiceError> {
        let sender = req
            .get("from_actor_id")
            .and_then(|v| v.as_str())
            .or(client)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("from_actor_id is required".to_string()))?
            .to_string();
        let recipient = req
            .get("to_actor_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("to_actor_id is required".to_string()))?
            .to_string();
        let payload_kind = req
            .get("payload_kind")
            .or_else(|| req.get("kind"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("payload_kind is required".to_string()))?
            .to_string();
        let payload = req.get("payload").cloned().unwrap_or(Value::Null);
        let preferred_channel = req
            .get("preferred_channel")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "screen_layer".to_string());
        let ts = req
            .get("now")
            .and_then(|v| v.as_str())
            .map(String::from)
            .unwrap_or_else(now_iso_utc);

        let (envelope, screen_layer_put) = {
            let mut g = self
                .inner
                .lock()
                .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;

            // 1. Fail-closed grant verification
            let (granted, grant_ref) =
                has_valid_party_or_share_grant_locked(&g, &sender, &recipient, req.get("grant"));
            if !granted {
                let reason = format!("actor '{sender}' has no valid grant for recipient '{recipient}'");
                let refusal = json!({
                    "receipt_id": format!("refusal:{}", random_hex(6)),
                    "evaluated_at": ts,
                    "from_actor_id": sender,
                    "to_actor_id": recipient,
                    "made_by": sender,
                    "payload_kind": payload_kind,
                    "preferred_channel": preferred_channel,
                    "grant_verified": false,
                    "reason": reason,
                });
                g.drops.refusals.push(refusal);
                save_drops_locked(&g);
                return Err(ServiceError::Forbidden(reason));
            }

            // 2. Resolve recipient effective posture (lock > dnd > knock > open)
            let effective_posture = if let Some(rp) = req
                .get("recipient_posture")
                .filter(|_| client.is_none()) // whether somebody is free is theirs to say
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                let norm = normalize_posture_token(&g.party_policies, rp);
                resolve_effective_posture(&g.party_policies, &norm, req.get("schedule_availability"))
            } else {
                resolve_actor_posture_locked(&g, &recipient, req.get("schedule_availability")).1
            };
            let posture_pol = posture_policy_of(&g.party_policies, &effective_posture);

            // 3. Route channel via DATA policy
            let fallback_channel = g
                .drop_channels
                .get("fallback_channel")
                .and_then(|v| v.as_str())
                .unwrap_or("inbox")
                .to_ascii_lowercase();
            let chan_cfg = g
                .drop_channels
                .get("channels")
                .and_then(|c| c.get(&preferred_channel));
            let requires_open = chan_cfg
                .and_then(|c| c.get("requires_open_or_live_session"))
                .and_then(|v| v.as_bool())
                .unwrap_or(preferred_channel == "screen_layer");

            let mut delivered_channel = preferred_channel.clone();
            let mut diverted = false;
            let mut divert_reason: Option<String> = None;

            if requires_open {
                let allow_direct = posture_pol
                    .get("allow_screen_drop")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false)
                    || (posture_pol
                        .get("allow_screen_drop_in_live_session")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false)
                        && has_live_session_locked(&g, &sender, &recipient));
                if !allow_direct {
                    delivered_channel = posture_pol
                        .get("divert_drop_to_channel")
                        .and_then(|v| v.as_str())
                        .map(|s| s.to_ascii_lowercase())
                        .unwrap_or_else(|| fallback_channel.clone());
                    diverted = delivered_channel != preferred_channel;
                    divert_reason = Some(format!(
                        "Recipient posture '{effective_posture}' does not permit live screen interruption; diverted cleanly to '{delivered_channel}'."
                    ));
                }
            }

            // 4. Build DropEnvelope + optional screen_layer_put
            let drop_id = format!("drop:{}", random_hex(6));
            let sl_put = if delivered_channel == "screen_layer" {
                let defaults = g.drop_channels.get("default_screen_placement");
                let p_obj = payload.as_object();
                let title = p_obj
                    .and_then(|o| o.get("title").or_else(|| o.get("label")))
                    .and_then(|v| v.as_str())
                    .map(String::from)
                    .unwrap_or_else(|| format!("{payload_kind} from {sender}"));
                let layer_prefix = defaults
                    .and_then(|d| d.get("layer_prefix"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("/drops")
                    .trim_end_matches('/');
                let safe_seg: String = sender
                    .chars()
                    .map(|c| {
                        if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
                            c
                        } else {
                            '-'
                        }
                    })
                    .take(64)
                    .collect();
                let layer_path = p_obj
                    .and_then(|o| o.get("layer_path"))
                    .and_then(|v| v.as_str())
                    .map(String::from)
                    .unwrap_or_else(|| format!("{layer_prefix}/{safe_seg}"));
                Some(json!({
                    "id": format!("drop:{drop_id}"),
                    "kind": payload_kind,
                    "title": title,
                    "x": p_obj.and_then(|o| o.get("x")).and_then(|v| v.as_f64()).unwrap_or(160.0),
                    "y": p_obj.and_then(|o| o.get("y")).and_then(|v| v.as_f64()).unwrap_or(140.0),
                    "width": p_obj.and_then(|o| o.get("width")).and_then(|v| v.as_f64()).unwrap_or(320.0),
                    "height": p_obj.and_then(|o| o.get("height")).and_then(|v| v.as_f64()).unwrap_or(220.0),
                    "layer_path": layer_path,
                    "made_by": sender,
                    "data": {
                        "drop_id": drop_id,
                        "from_actor_id": sender,
                        "to_actor_id": recipient,
                        "payload_kind": payload_kind,
                        "payload": payload,
                    },
                }))
            } else {
                None
            };

            let canonical = serde_json::to_string(&json!({
                "payload_kind": payload_kind,
                "payload": payload,
            }))
            .unwrap_or_default();
            let digest = sha256_hex(canonical.as_bytes());

            let env = json!({
                "drop_id": drop_id,
                "from_actor_id": sender,
                "to_actor_id": recipient,
                "made_by": sender,
                "payload_kind": payload_kind,
                "payload": payload,
                "preferred_channel": preferred_channel,
                "delivered_channel": delivered_channel,
                "diverted": diverted,
                "divert_reason": divert_reason,
                "recipient_effective_posture": effective_posture,
                "grant_ref": grant_ref,
                "screen_layer_put": sl_put,
                "acked": false,
                "acked_at": Value::Null,
                "acked_by": Value::Null,
                "created_at": ts,
                "audit_receipt": {
                    "receipt_id": format!("receipt:{}", random_hex(6)),
                    "evaluated_at": ts,
                    "from_actor_id": sender,
                    "to_actor_id": recipient,
                    "made_by": sender,
                    "grant_verified": true,
                    "grant_ref": grant_ref,
                    "preferred_channel": preferred_channel,
                    "delivered_channel": delivered_channel,
                    "diverted": diverted,
                    "divert_reason": divert_reason,
                    "recipient_effective_posture": effective_posture,
                    "payload_digest_sha256": digest,
                }
            });

            g.drops.drops.push(env.clone());
            save_drops_locked(&g);
            (env, sl_put)
        };

        // If delivered directly to screen_layer, place it onto ServiceState's screen-layer items!
        if let Some(Value::Object(ref put_obj)) = screen_layer_put {
            let _ = state.put_placed_item(put_obj, &sender);
        }

        let drop_id = envelope
            .get("drop_id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        Ok(json!({
            "ok": true,
            "drop_id": drop_id,
            "drop": envelope,
        }))
    }

    fn op_drop_list(
        &self,
        req: &Map<String, Value>,
        client: Option<&str>,
    ) -> Result<Value, ServiceError> {
        let actor_id = req
            .get("actor_id")
            .and_then(|v| v.as_str())
            .or(client)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("actor_id is required".to_string()))?;
        let channel = req
            .get("channel")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty());
        let unread_only = req
            .get("unread_only")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let include_sent = req
            .get("include_sent")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

        let g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        let drops: Vec<Value> = g
            .drops
            .drops
            .iter()
            .filter(|row| {
                let matches_actor = row.get("to_actor_id").and_then(|v| v.as_str()) == Some(actor_id)
                    || (include_sent
                        && row.get("from_actor_id").and_then(|v| v.as_str()) == Some(actor_id));
                if !matches_actor {
                    return false;
                }
                if let Some(ref ch) = channel {
                    if row
                        .get("delivered_channel")
                        .and_then(|v| v.as_str())
                        .map(|s| s.to_ascii_lowercase())
                        .as_deref()
                        != Some(ch.as_str())
                    {
                        return false;
                    }
                }
                if unread_only && row.get("acked").and_then(|v| v.as_bool()) == Some(true) {
                    return false;
                }
                true
            })
            .cloned()
            .collect();
        let count = drops.len();
        Ok(json!({
            "ok": true,
            "drops": drops,
            "count": count,
        }))
    }

    fn op_drop_ack(
        &self,
        state: &ServiceState,
        req: &Map<String, Value>,
        client: Option<&str>,
    ) -> Result<Value, ServiceError> {
        let drop_id = req
            .get("drop_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("drop_id is required".to_string()))?;
        // An AI answers for itself, whatever name it gives.
        let said = req.get("actor_id").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty());
        let actor_id = client.or(said).unwrap_or(OWNER).to_string();
        let its_names = client.is_some().then(|| names_of(state, &actor_id)).unwrap_or_default();
        let ts = req
            .get("now")
            .and_then(|v| v.as_str())
            .map(String::from)
            .unwrap_or_else(now_iso_utc);

        let mut g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("surfaces_party lock poisoned".to_string()))?;
        let mut found: Option<Value> = None;
        for row in g.drops.drops.iter_mut() {
            if row.get("drop_id").and_then(|v| v.as_str()) == Some(drop_id) {
                let to = row["to_actor_id"].as_str().unwrap_or_default();
                if to != actor_id && !its_names.iter().any(|name| name == to) {
                    return Err(ServiceError::Forbidden(format!("only {to} can say that this arrived")));
                }
                if let Some(obj) = row.as_object_mut() {
                    obj.insert("acked".to_string(), Value::Bool(true));
                    obj.insert("acked_at".to_string(), Value::String(ts.clone()));
                    obj.insert("acked_by".to_string(), Value::String(actor_id.clone()));
                }
                found = Some(row.clone());
                break;
            }
        }
        let Some(drop_row) = found else {
            return Err(ServiceError::NotFound(format!("unknown drop_id: {drop_id}")));
        };
        save_drops_locked(&g);
        Ok(json!({
            "ok": true,
            "drop": drop_row,
        }))
    }
}

// ------------------------------------------------------------------ Internal Locked Helpers

fn resolve_room_id_locked(g: &SurfacesPartyInner, req: &Map<String, Value>) -> Option<String> {
    req.get("room_id")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .or_else(|| g.active_room_id.clone())
        .or_else(|| g.rooms.keys().next().cloned())
}

fn publish_surface_locked(
    g: &mut SurfacesPartyInner,
    spec: &Map<String, Value>,
    room_id_override: Option<&str>,
    ai: Option<&str>,
) -> Result<PublishedSurface, ServiceError> {
    let resolved_id = room_id_override
        .map(String::from)
        .or_else(|| resolve_room_id_locked(g, spec));
    let Some(ref mut room) = resolved_id.and_then(|id| g.rooms.get_mut(&id)) else {
        return Err(ServiceError::BadRequest(
            "Ask the person to open a room in xDive first.".to_string(),
        ));
    };
    let surface_id = spec
        .get("surface_id")
        .or_else(|| spec.get("id"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .unwrap_or_else(|| format!("surf_{}", random_hex(5)));
    let kind = spec
        .get("surface_kind")
        .or_else(|| spec.get("kind"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("display")
        .to_string();
    let title = spec
        .get("title")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .unwrap_or_else(|| format!("{kind}:{surface_id}"));
    let width = spec
        .get("width")
        .and_then(|v| v.as_f64())
        .filter(|&v| v > 0.0)
        .unwrap_or(1440.0);
    let height = spec
        .get("height")
        .and_then(|v| v.as_f64())
        .filter(|&v| v > 0.0)
        .unwrap_or(900.0);
    let acl_mode = spec
        .get("acl_mode")
        .and_then(|v| v.as_str())
        .unwrap_or("draw")
        .to_string();
    // Publishing describes a surface for drawing. Only the app starts capture.
    let owner_actor = if let Some(ai) = ai {
        if room.surfaces.get(&surface_id).is_some_and(|old| old.owner_actor != ai)
            || spec.get("owner_actor").is_some_and(|owner| owner != ai)
            || spec.contains_key("layer_path") || spec.contains_key("provider_id")
        {
            return Err(ServiceError::Forbidden("Publish only your own surface.".into()));
        }
        ai.to_string()
    } else {
        spec.get("owner_actor").and_then(Value::as_str).unwrap_or(&room.host_actor).to_string()
    };
    let layer_path = spec
        .get("layer_path")
        .and_then(|v| v.as_str())
        .map(String::from)
        .unwrap_or_else(|| format!("/surfaces/{surface_id}"));
    let provider_id = spec
        .get("provider_id")
        .and_then(|v| v.as_str())
        .map(String::from)
        .unwrap_or_else(|| kind.clone());

    let surf = PublishedSurface {
        surface_id: surface_id.clone(),
        title,
        kind,
        width,
        height,
        acl_mode,
        owner_actor,
        layer_path,
        provider_id,
    };
    if let Some(bridge) = room.bridge.as_ref() {
        bridge.register_surface(&json!({
            "surface_id": surf.surface_id,
            "kind": surf.kind,
            "owner_actor": surf.owner_actor,
            "title": surf.title,
            "acl_mode": surf.acl_mode,
            "width": surf.width,
            "height": surf.height,
            "bounds": spec.get("bounds").cloned().unwrap_or(Value::Null),
        }));
    }
    room.surfaces.insert(surface_id, surf.clone());
    Ok(surf)
}

#[allow(clippy::too_many_arguments)]
fn upsert_grant_locked(
    g: &mut SurfacesPartyInner,
    target_type: &str,
    target_id: &str,
    actor_ids: &[String],
    group_ids: &[String],
    preset: Option<&str>,
    capabilities: Option<&[String]>,
    actor_capabilities: Option<&BTreeMap<String, Vec<String>>>,
    title: Option<&str>,
    until: Option<&str>,
    link: bool,
) -> Value {
    let clean_id = clean_target_id(target_id);
    let grant_addr = share_grant_address(target_type, &clean_id);
    let ts = now_iso_utc();

    let default_caps: Vec<String> = if let Some(caps) = capabilities {
        caps.to_vec()
    } else if let Some(p) = preset {
        resolve_preset_caps(&g.surface_policies, p)
    } else {
        vec!["view".to_string()]
    };

    let mut principals: Vec<String> = Vec::new();
    for raw in actor_ids.iter().chain(group_ids.iter()) {
        let p = raw.trim();
        if !p.is_empty() && !principals.iter().any(|x| x == p) {
            principals.push(p.to_string());
        }
    }

    let raw_link_key = if link {
        Some(format!("sk_{}", random_hex(24)))
    } else {
        None
    };
    let link_digest = raw_link_key
        .as_ref()
        .map(|k| format!("sha256:{}", sha256_hex(k.as_bytes())));

    let rec = g
        .grants
        .entry(grant_addr.clone())
        .or_insert_with(|| ShareGrantRecord {
            grant: grant_addr.clone(),
            target_type: target_type.to_string(),
            target_id: clean_id.clone(),
            title: title.unwrap_or("").to_string(),
            principals: Vec::new(),
            actor_capabilities: BTreeMap::new(),
            until: until.map(String::from),
            link_key_digest: None,
            active: true,
            created_at: ts.clone(),
            updated_at: ts.clone(),
        });

    rec.active = true;
    rec.updated_at = ts;
    if let Some(t) = title {
        rec.title = t.to_string();
    }
    if let Some(u) = until {
        rec.until = Some(u.to_string());
    }
    for p in &principals {
        if !rec.principals.iter().any(|x| x == p) {
            rec.principals.push(p.clone());
        }
        let caps_for_actor = actor_capabilities
            .and_then(|m| m.get(p))
            .cloned()
            .unwrap_or_else(|| default_caps.clone());
        rec.actor_capabilities.insert(p.clone(), caps_for_actor);
    }
    if let Some(d) = link_digest {
        rec.link_key_digest = Some(d);
        rec.actor_capabilities
            .insert("link".to_string(), default_caps.clone());
    }

    let mut out = grant_record_to_access_json(rec);
    if let Some(raw_k) = raw_link_key {
        out["link_key"] = Value::String(raw_k);
    }
    save_grants_locked(g);
    out
}

fn grant_record_to_access_json(rec: &ShareGrantRecord) -> Value {
    json!({
        "ok": true,
        "grant": rec.grant,
        "active": rec.active,
        "target": {
            "type": rec.target_type,
            "id": rec.target_id,
        },
        "title": rec.title,
        "principals": rec.principals,
        "actor_capabilities": rec.actor_capabilities,
        "until": rec.until,
        "has_link": rec.link_key_digest.is_some(),
        "created_at": rec.created_at,
        "updated_at": rec.updated_at,
    })
}

fn list_grants_locked(g: &SurfacesPartyInner) -> Vec<Value> {
    g.grants
        .values()
        .map(grant_record_to_access_json)
        .collect()
}

/// A grant counts only when this Mac stored it, it is on, it has not run out, it names `sender`, and it is
/// for `recipient`. The caller's value can only name a stored grant, never be one: a name that matches no
/// stored grant that passes these checks is refused. Party grants (`owner<-peer`) are for their owner. A share
/// grant is for the owner of the room it names (this Mac's owner, or the name they host it under); a share on another kind of target has no
/// stored owner, so it is refused. An end the code can't read as a time is an end that has passed.
fn has_valid_party_or_share_grant_locked(
    g: &SurfacesPartyInner,
    sender: &str,
    recipient: &str,
    inline_grant: Option<&Value>,
) -> (bool, Option<String>) {
    if sender == recipient {
        return (true, Some(format!("self:{sender}")));
    }
    let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0.0, |d| d.as_secs_f64());
    let not_run_out = |until: Option<&str>| match until.map(str::trim).filter(|u| !u.is_empty()) {
        None => true,
        Some(u) => crate::app_status::parse_iso_timestamp(u).is_some_and(|t| t > now),
    };
    let party = g.party.grants.values().filter_map(|gr| {
        let for_this_pair = gr.get("owner_actor_id").and_then(Value::as_str) == Some(recipient)
            && gr.get("peer_actor_id").and_then(Value::as_str) == Some(sender);
        let on = gr.get("active").and_then(Value::as_bool) == Some(true);
        let until = gr.get("until").and_then(Value::as_str);
        let name = gr.get("grant_ref").and_then(Value::as_str)?;
        (for_this_pair && on && not_run_out(until)).then(|| name.to_string())
    });
    let share = g.grants.values().filter_map(|rec| {
        let owned_by_recipient = rec.target_type == "surface-room"
            && g.rooms.get(&rec.target_id).is_some_and(|room| recipient == OWNER || room.host_actor == recipient);
        let names_sender = rec.principals.iter().any(|p| {
            p == sender || sender.strip_prefix(p.as_str()).is_some_and(|rest| rest.starts_with('~') && rest.len() > 1)
        });
        (rec.active && names_sender && owned_by_recipient && not_run_out(rec.until.as_deref()))
            .then(|| rec.grant.clone())
    });
    let named = inline_grant.and_then(|v| {
        v.as_str()
            .or_else(|| v.get("grant").and_then(Value::as_str))
            .or_else(|| v.get("grant_ref").and_then(Value::as_str))
    });
    match party.chain(share).find(|name| named.map_or(true, |n| n == name.as_str())) {
        Some(name) => (true, Some(name)),
        None => (false, None),
    }
}

fn has_live_session_locked(g: &SurfacesPartyInner, sender: &str, recipient: &str) -> bool {
    g.party
        .sessions
        .get(recipient)
        .map(|m| m.contains_key(sender))
        .unwrap_or(false)
        || g.party
            .sessions
            .get(sender)
            .map(|m| m.contains_key(recipient))
            .unwrap_or(false)
}

fn resolve_actor_posture_locked(
    g: &SurfacesPartyInner,
    actor_id: &str,
    explicit_sched: Option<&Value>,
) -> (String, String, Value, Option<String>) {
    let default_posture = g
        .party_policies
        .get("default_posture")
        .and_then(|v| v.as_str())
        .unwrap_or("knock");
    let room = g.party.rooms.get(actor_id);
    let configured = room
        .and_then(|r| r.get("posture"))
        .and_then(|v| v.as_str())
        .unwrap_or(default_posture)
        .to_string();
    let sched = explicit_sched.or_else(|| room.and_then(|r| r.get("schedule_availability")));
    let mut effective = resolve_effective_posture(&g.party_policies, &configured, sched);
    if actor_id == OWNER {
        let now = Value::Array(owner_windows_now(&g.party_path.with_file_name("chimes-schedules.json"), local_now()));
        effective = resolve_effective_posture(&g.party_policies, &effective, Some(&now));
    }
    let policy = posture_policy_of(&g.party_policies, &effective);
    let updated_at = room
        .and_then(|r| r.get("updated_at"))
        .and_then(|v| v.as_str())
        .map(String::from);
    (configured, effective, policy, updated_at)
}

/// Puts a knock on the owner's room in front of them, as a card that waits for their answer.
fn ask_owner(state: &ServiceState, knock: &Value) -> Result<(), ServiceError> {
    if knock["to_actor_id"] != OWNER {
        return Ok(());
    }
    let from = knock["from_actor_id"].as_str().unwrap_or_default();
    let actors = state.list_actors(None);
    let known = actors["actors"].as_array().and_then(|rows| crate::chats::who_is(rows, from));
    let name = ["name", "session_title"]
        .iter()
        .find_map(|key| known?[key].as_str().filter(|n| !n.trim().is_empty()))
        .unwrap_or(from);
    let card = json!({
        "decision_id": knock["knock_id"],
        "title": format!("{name} wants to join your room"),
        "summary": knock["note"],
        "made_by": name,
        "metadata": { "knock_id": knock["knock_id"] },
        "choices": [
            { "id": "accept", "label": "Let in", "kind": "approve", "variant": "primary" },
            { "id": "decline", "label": "Decline", "kind": "dismiss", "variant": "secondary" },
        ],
    });
    state.put_decision(card.as_object().expect("an object")).map(|_| ())
}

/// Tells the app that something came for the owner. The content stays in the inbox.
fn announce_to_owner(state: &ServiceState, kind: &str, item: &Value) {
    if item["to_actor_id"] == OWNER {
        state.broadcast_ws(&json!({ "type": kind, "from_actor_id": item["from_actor_id"], "note": item["note"] }));
    }
}

/// The longest a share can last: the relay gives no pass for more than a day.
const MAX_SHARE_SECONDS: u64 = 86_400;

/// The person whose Mac this is.
pub(crate) const OWNER: &str = "actor:local";

fn may_open_room(room: &str, client: Option<&str>, manages_room: bool) -> bool {
    manages_room || (room != OWNER && client == Some(room))
}

const ONLY_THE_OWNER_OPENS: &str =
    "Only the person can let somebody into their room. Their card is waiting in xDive. You can turn somebody away, or lock the room.";

/// Everything a connected AI can be addressed by.
fn names_of(state: &ServiceState, client: &str) -> Vec<String> {
    let actors = state.list_actors(None);
    let its = |row: &&Value| row["id"] == client || row["client"] == client;
    let row = actors["actors"].as_array().and_then(|rows| rows.iter().find(its));
    ["id", "client", "canonical_key", "name"].iter().filter_map(|key| row?[*key].as_str()).map(String::from).collect()
}

/// Weekday (0 is Sunday) and minutes after midnight, on this Mac's clock.
fn local_now() -> (usize, i64) {
    #[repr(C)]
    struct Tm {
        sec: i32, min: i32, hour: i32, mday: i32, mon: i32, year: i32, wday: i32, yday: i32, isdst: i32,
        gmtoff: i64,
        zone: *const std::ffi::c_char,
    }
    extern "C" {
        fn localtime_r(clock: *const i64, result: *mut Tm) -> *mut Tm;
    }
    let clock = now_unix_ms() / 1000;
    let mut tm = std::mem::MaybeUninit::<Tm>::zeroed();
    // SAFETY: `Tm` has the layout of the system's `struct tm`, and an all-zero one is valid.
    let tm = unsafe {
        localtime_r(&clock, tm.as_mut_ptr());
        tm.assume_init()
    };
    (tm.wday as usize % 7, i64::from(tm.hour * 60 + tm.min))
}

/// Postures of the owner's schedules that are on now, from the file the app's Settings saves.
/// A window that runs past midnight belongs to the day it started.
fn owner_windows_now(file: &Path, (weekday, minute): (usize, i64)) -> Vec<Value> {
    const DAYS: [&str; 7] = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"];
    let saved: Value = fs::read_to_string(file).ok().and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_default();
    let at = |w: &Value, key: &str| -> Option<i64> {
        let (h, m) = w.get(key)?.as_str()?.split_once(':')?;
        Some(h.trim().parse::<i64>().ok()? * 60 + m.trim().parse::<i64>().ok()?)
    };
    let is_on = |w: &Value| {
        let on = |day: &str| w["days"].as_array().is_some_and(|d| d.iter().any(|v| v.as_str() == Some(day)));
        let (Some(start), Some(end)) = (at(w, "start_hhmm"), at(w, "end_hhmm")) else { return false };
        let (today, yesterday) = (on(DAYS[weekday]), on(DAYS[(weekday + 6) % 7]));
        w["enabled"] == true
            && if start < end {
                today && (start..end).contains(&minute)
            } else {
                (today && minute >= start) || (yesterday && minute < end)
            }
    };
    let windows = saved["schedules"].as_array().map(Vec::as_slice).unwrap_or_default();
    windows.iter().filter(|w| is_on(w)).map(|w| w["posture"].clone()).collect()
}

fn normalize_posture_token(policies: &Value, raw: &str) -> String {
    let tok = raw.trim().to_ascii_lowercase();
    if let Some(mapped) = policies
        .get("schedule_aliases")
        .and_then(|m| m.get(&tok))
        .and_then(|v| v.as_str())
    {
        return mapped.trim().to_ascii_lowercase();
    }
    tok
}

fn posture_priority(policies: &Value, posture: &str) -> i64 {
    if let Some(p) = policies
        .get("posture_priority")
        .and_then(|m| m.get(posture))
        .and_then(|v| v.as_i64())
    {
        return p;
    }
    match posture {
        "lock" => 400,
        "dnd" => 300,
        "knock" => 200,
        "open" => 100,
        _ => 200,
    }
}

fn resolve_effective_posture(policies: &Value, base: &str, schedule: Option<&Value>) -> String {
    let mut winner = normalize_posture_token(policies, base);
    let mut winner_prio = posture_priority(policies, &winner);
    let mut cands = Vec::new();
    if let Some(s) = schedule {
        extract_schedule_postures(policies, s, &mut cands);
    }
    for cand in cands {
        let prio = posture_priority(policies, &cand);
        if prio > winner_prio {
            winner = cand;
            winner_prio = prio;
        }
    }
    winner
}

fn extract_schedule_postures(policies: &Value, val: &Value, out: &mut Vec<String>) {
    match val {
        Value::String(s) if !s.trim().is_empty() => {
            out.push(normalize_posture_token(policies, s));
        }
        Value::Array(arr) => {
            for item in arr {
                extract_schedule_postures(policies, item, out);
            }
        }
        Value::Object(obj) => {
            if obj.get("lock").and_then(|v| v.as_bool()) == Some(true)
                || obj.get("locked").and_then(|v| v.as_bool()) == Some(true)
            {
                out.push("lock".to_string());
            }
            if obj.get("dnd").and_then(|v| v.as_bool()) == Some(true)
                || obj.get("do_not_disturb").and_then(|v| v.as_bool()) == Some(true)
            {
                out.push("dnd".to_string());
            }
            for k in [
                "effective_posture",
                "party_posture",
                "posture",
                "availability",
                "mode",
                "state",
            ] {
                if let Some(s) = obj.get(k).and_then(|v| v.as_str()).filter(|s| !s.trim().is_empty())
                {
                    out.push(normalize_posture_token(policies, s));
                }
            }
            for lk in ["active_windows", "windows", "rules", "schedules"] {
                if let Some(v) = obj.get(lk) {
                    extract_schedule_postures(policies, v, out);
                }
            }
        }
        _ => {}
    }
}

fn posture_policy_of(policies: &Value, posture: &str) -> Value {
    if let Some(row) = policies.get("postures").and_then(|m| m.get(posture)) {
        return row.clone();
    }
    policies
        .get("postures")
        .and_then(|m| m.get("knock"))
        .cloned()
        .unwrap_or_else(|| json!({ "priority": 200, "allow_knock": true, "allow_screen_drop": false }))
}

fn resolve_preset_caps(surface_policies: &Value, preset: &str) -> Vec<String> {
    let key = preset.trim().to_ascii_lowercase();
    let Some(row) = surface_policies.get("acl_modes").and_then(|m| m.get(&key)) else {
        return vec![if key.is_empty() { "view".to_string() } else { key }];
    };
    let mut caps = Vec::new();
    if row.get("can_view_stream").and_then(|v| v.as_bool()).unwrap_or(true) {
        caps.push("view".to_string());
    }
    if row.get("can_draw_own_layer").and_then(|v| v.as_bool()).unwrap_or(false) {
        caps.push("draw".to_string());
    }
    if row.get("can_send_cursor").and_then(|v| v.as_bool()).unwrap_or(false) {
        caps.push("cursor".to_string());
    }
    if row.get("can_control_host_input").and_then(|v| v.as_bool()).unwrap_or(false) {
        caps.push("control".to_string());
    }
    if caps.is_empty() {
        vec![key]
    } else {
        caps
    }
}

fn resolve_grant_scope_caps(party_policies: &Value, scope: &str) -> Vec<String> {
    if let Some(arr) = party_policies
        .get("grant_scopes")
        .and_then(|m| m.get(scope).or_else(|| m.get(&scope.to_ascii_lowercase())))
        .and_then(|v| v.as_array())
    {
        let caps: Vec<String> = arr
            .iter()
            .filter_map(|x| x.as_str().map(String::from))
            .collect();
        if !caps.is_empty() {
            return caps;
        }
    }
    vec![scope.to_string()]
}

fn atomic_write_json<T: Serialize>(path: &Path, val: &T) {
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let tmp = path.with_extension(format!("json.{}.tmp", now_unix_ms()));
    if let Ok(s) = serde_json::to_string_pretty(val) {
        if fs::write(&tmp, format!("{s}\n")).is_ok() {
            let _ = fs::rename(&tmp, path);
        }
    }
}

fn save_grants_locked(g: &SurfacesPartyInner) {
    let f = PersistedGrantsFile {
        records: g.grants.clone(),
    };
    atomic_write_json(&g.grants_path, &f);
}

fn save_party_locked(g: &SurfacesPartyInner) {
    atomic_write_json(&g.party_path, &g.party);
}

fn save_drops_locked(g: &SurfacesPartyInner) {
    atomic_write_json(&g.drops_path, &g.drops);
}

fn load_read_data_json(roots: &[PathBuf], file_name: &str) -> Option<Value> {
    let relative_candidates = [
        PathBuf::from("tools")
            .join("share-live-screens-and-surfaces")
            .join("read-data")
            .join(file_name),
        PathBuf::from("Contents")
            .join("Resources")
            .join("brain")
            .join("tools")
            .join("share-live-screens-and-surfaces")
            .join("read-data")
            .join(file_name),
        PathBuf::from("app")
            .join("Sources")
            .join("XdiveClient")
            .join("Resources")
            .join("Tokens")
            .join(file_name),
        PathBuf::from("Tokens").join(file_name),
    ];
    for root in roots {
        for rel in &relative_candidates {
            let cand = root.join(rel);
            if let Ok(raw) = fs::read_to_string(&cand) {
                if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                    return Some(v);
                }
            }
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            for cand in [
                dir.join("../Resources/brain/tools/share-live-screens-and-surfaces/read-data").join(file_name),
                dir.join("../Resources/Tokens").join(file_name),
            ] {
                if let Ok(raw) = fs::read_to_string(&cand) {
                    if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                        return Some(v);
                    }
                }
            }
        }
    }
    None
}

fn default_share_transports() -> Value {
    json!({
        "schema": "trillion.share-transports.v1",
        "probe_policy": {
            "decide_once_cache_ttl_ms": 300000,
            "probe_timeout_ms": 1800,
            "parallel_global_race": true,
            "health_path": "/healthz"
        },
        "reach_scopes": {
            "global": {
                "id": "global",
                "label": "Global internet",
                "plain_status": "Live • Anyone with link can join",
                "allow_default_copy_link": true,
                "primary_action": "Copy link",
                "secondary_action": "Stop",
                "requires_https": true
            },
            "lan": {
                "id": "lan",
                "label": "Same Wi-Fi only",
                "plain_status": "Same Wi-Fi only — teammates outside your network cannot open this link",
                "allow_default_copy_link": true,
                "primary_action": "Copy Wi-Fi link",
                "secondary_action": "Retry connection",
                "requires_https": false
            },
            "loopback": {
                "id": "loopback",
                "label": "This Mac only",
                "plain_status": "This Mac only — connect internet relay to share remotely",
                "allow_default_copy_link": false,
                "primary_action": "Retry connection",
                "requires_https": false
            }
        },
        "routes": [
            {
                "id": "managed_goxdive_rendezvous",
                "priority": 10,
                "enabled": true,
                "default_visible": true,
                "user_editable_origin": false,
                "reach_scope": "global",
                "kind": "https_rendezvous",
                "origin": "https://join.goxdive.com",
                "origin_env": "XDIVE_LIVE_SHARE_ORIGIN",
                "label": "Managed global relay"
            },
            {
                "id": "custom_self_hosted_relay",
                "priority": 30,
                "enabled": true,
                "default_visible": false,
                "user_editable_origin": true,
                "reach_scope": "global",
                "kind": "https_rendezvous",
                "origin": null,
                "origin_env": "XDIVE_CUSTOM_RELAY_URL",
                "label": "Custom self-hosted HTTPS relay"
            },
            {
                "id": "loopback_this_mac_only",
                "priority": 99,
                "enabled": true,
                "default_visible": false,
                "reach_scope": "loopback",
                "kind": "loopback_only",
                "origin": null,
                "allow_default_copy_link": false,
                "label": "This Mac only"
            }
        ]
    })
}

fn default_surface_policies() -> Value {
    json!({
        "acl_modes": {
            "view": { "can_view_stream": true, "can_send_cursor": false, "can_draw_own_layer": false, "can_control_host_input": false },
            "draw": { "can_view_stream": true, "can_send_cursor": true, "can_draw_own_layer": true, "can_control_host_input": false },
            "control": { "can_view_stream": true, "can_send_cursor": true, "can_draw_own_layer": true, "can_control_host_input": true }
        },
        "webrtc": {
            "ice_servers": [{ "urls": ["stun:stun.l.google.com:19302", "stun:stun.cloudflare.com:3478"] }]
        }
    })
}

/// The rules the app shows, so both use the same ones.
fn default_party_policies() -> Value {
    serde_json::from_str(include_str!(
        "../../../app/Sources/XdiveClient/Resources/Tokens/party-policies.json"
    ))
    .expect("party-policies.json is valid")
}

fn default_drop_channels() -> Value {
    json!({
        "default_channel": "screen_layer",
        "fallback_channel": "inbox",
        "channels": {
            "screen_layer": { "requires_open_or_live_session": true, "divert_to_when_unavailable": "inbox", "emits_screen_layer_put": true },
            "inbox": { "requires_open_or_live_session": false, "emits_screen_layer_put": false }
        },
        "default_screen_placement": { "x": 160.0, "y": 140.0, "width": 320.0, "height": 220.0, "layer_prefix": "/drops" }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::ServiceConfig;
    use std::sync::atomic::AtomicUsize;

    /// With a share running, "everyone", "organize this" and a new AI still mean the room on the screen.
    #[test]
    fn a_running_share_is_not_the_room_the_person_is_in() {
        let dir = std::env::temp_dir().join(format!("xdive-share-and-room-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let state = ServiceState::new(ServiceConfig { enable_native_engines: false, auto_approve_rules_path: dir.join("auto-approve-rules.json"), ..Default::default() });
        let start = |args: Value| state.spawn_peer(args.as_object().unwrap()).unwrap()["peer"].clone();
        let ann = start(json!({ "harness_kind": "turn", "name": "Ann", "room_id": "main" }));
        let dee = start(json!({ "harness_kind": "turn", "name": "Dee", "room_id": "studio" }));
        state.surfaces_party().inner.lock().unwrap().active_room_id = Some("room_9c9e6c367801".to_string());

        let everyone = state.collect_broadcast_actor_targets(None);
        let is_asked = |peer: &Value| everyone.iter().any(|id| peer["id"] == id.as_str());
        assert!(is_asked(&ann) && !is_asked(&dee), "only who is in this room: {everyone:?}");

        assert_eq!(start(json!({ "harness_kind": "turn", "name": "Bo" }))["room_id"], "main", "a new one comes where the person is");

        state.register_present("mcp_7", json!({ "name": "Juno" }).as_object().unwrap()).unwrap();
        let organized = crate::socket::dispatch_op(&state, "organize", json!({ "pin": ["Ann"] }).as_object().unwrap(), Some("mcp_7"), None);
        let said = organized.unwrap_or_else(|refused| panic!("{}", refused.message()));
        assert!(said.as_str().unwrap().starts_with("Juno pinned Ann."), "{said}");

        let made = state.create_or_activate_room(json!({ "id": "studio", "name": "Studio", "activate": false }).as_object().unwrap()).unwrap();
        assert_eq!(made["active_room_id"], "main", "a room made beside it changes nothing about that");
        let _ = fs::remove_dir_all(dir);
    }

    fn test_state(_dir: &Path) -> ServiceState {
        ServiceState::new(ServiceConfig::default())
    }

    fn repo_root() -> PathBuf {
        PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .and_then(|p| p.parent())
            .expect("xdive repo root")
            .to_path_buf()
    }

    fn temp_test_dir(tag: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!("xdive-surfaces-party-{tag}-{}", random_hex(5)));
        let _ = fs::create_dir_all(&p);
        p
    }

    #[test]
    fn h4_origin_classifier_fail_closed_security() {
        for loopback in [
            "http://127.0.0.1:8765",
            "http://127.0.0.1:49152/r/abc",
            "http://localhost:8791",
            "https://foo.localhost",
            "http://[::1]:8791",
            "http://0.0.0.0:8791",
        ] {
            let cls = classify_origin_reach_scope(loopback);
            assert_eq!(cls.reach_scope, "loopback", "failed for {loopback}");
            assert!(!cls.allow_default_copy_link, "must refuse copy for {loopback}");
            assert!(!cls.allowed_for_remote);
        }

        for lan in [
            "http://192.168.1.42:8791",
            "http://10.0.0.15:8791",
            "http://172.16.4.2:8791",
            "http://macbook.local:8791",
        ] {
            let cls = classify_origin_reach_scope(lan);
            assert_eq!(cls.reach_scope, "lan", "failed for {lan}");
            assert!(cls.allow_default_copy_link);
            assert!(!cls.allowed_for_remote);
        }

        let insecure = classify_origin_reach_scope("http://join.goxdive.com");
        assert_eq!(insecure.reach_scope, "insecure_public_http");
        assert!(!insecure.allow_default_copy_link);
        assert!(!insecure.allowed_for_remote);

        let global = classify_origin_reach_scope("https://join.goxdive.com");
        assert_eq!(global.reach_scope, "global");
        assert!(global.allow_default_copy_link);
        assert!(global.allowed_for_remote);
    }

    #[test]
    fn this_mac_only_never_contacts_a_server() {
        let dir = temp_test_dir("local");
        let state = test_state(&dir);
        let store = SurfacesPartyStore::with_test_transports_and_probe(
            &dir, &[], json!({"routes": [{"id":"relay", "origin":"https://relay.test", "user_editable_origin":true}]}),
            Arc::new(|_, _, _| panic!("This Mac only must not probe a server")),
        );
        let req = json!({"preferred_route_id":"loopback_this_mac_only", "custom_origin":"https://relay.test",
                         "signal_url":"http://127.0.0.1:9", "force_probe":true});
        for op in ["surface_routes", "surface_share", "surface_list"] {
            let answer = store.dispatch_surface_op(&state, op, req.as_object().unwrap(), None).unwrap();
            assert_eq!(answer["reach_scope"], "loopback");
            assert_eq!(answer["allow_default_copy_link"], false);
            assert!(answer["signal_url"].as_str().unwrap_or_default().is_empty());
            assert!(answer["public_url"].is_null());
        }
    }

    #[test]
    fn only_the_app_controls_a_room_and_each_ai_publishes_its_own_work() {
        let dir = temp_test_dir("room-owner");
        let state = test_state(&dir);
        let store = SurfacesPartyStore::with_test_transports_and_probe(
            &dir, &[], json!({"routes":[]}), Arc::new(|_, _, _| panic!("no relay here")),
        );
        let ask = |op, body: Value, who| store.dispatch_surface_op(&state, op, body.as_object().unwrap(), who);
        let ai = Some("mcp_writer");
        let request = json!({"room_id":"new", "signal_url":"http://127.0.0.1:9", "host_actor":"person"});
        let refused = ask("surface_share", request.clone(), ai);
        assert!(refused.is_err() || refused.unwrap()["ok"] == false);
        assert_eq!(ask("surface_list", json!({}), None).unwrap()["active"], false);
        let room = ask("surface_share", json!({"room_id":"here","surfaces":[{"surface_id":"display"}]}), None).unwrap();
        for op in ["surface_stop", "surface_revoke", "surface_join", "surface_acl"] {
            assert!(ask(op, json!({"actor_id":"guest","acl_mode":"control"}), ai).is_err(), "{op}");
        }
        for op in ["share_grant", "share_revoke"] {
            assert!(ask(op, json!({"target_type":"surface-room", "target_id":"here"}), ai).is_err());
        }
        let refused = ask("surface_share", request, ai);
        assert!(refused.is_err() || refused.unwrap()["ok"] == false);
        let list = ask("surface_list", json!({}), ai).unwrap();
        assert_eq!(list["room_id"], "here");
        for key in ["host_token","host_url","public_url","e2ee_key","invites"] {
            assert!(list[key].is_null(), "{key}");
        }
        assert!(ask("surface_publish", json!({"surface_id":"display","owner_actor":"person"}), ai).is_err());
        let own = json!({"surface_id":"draft", "surface_kind":"window"});
        assert_eq!(ask("surface_publish", own.clone(), ai).unwrap()["owner_actor"], "mcp_writer");
        assert!(ask("surface_publish", own, Some("mcp_reader")).is_err());
        let still = ask("surface_list", json!({}), None).unwrap();
        assert_eq!(still["room_id"], room["room_id"]);
        assert_eq!(still["e2ee_key"], room["e2ee_key"]);
        assert_eq!(still["surfaces"].as_array().unwrap().len(), 2);
    }

    #[test]
    fn h1_loopback_hard_refusal_blocks_default_copy_and_forbids_8765_sham() {
        let dir = temp_test_dir("h1");
        let state = test_state(&dir);
        let blackhole: ProbeFn = Arc::new(|_, _, _| ProbeOutcome {
            ok: false,
            status: 0,
            latency_ms: 1,
            reason: "BLACKHOLED".to_string(),
        });
        let store = SurfacesPartyStore::with_test_transports_and_probe(
            &dir,
            &[repo_root()],
            default_share_transports(),
            blackhole,
        );

        let req: Map<String, Value> = serde_json::from_value(json!({
            "host_actor": "host",
            "peer_actor": "link",
            "peer_acl": "draw"
        }))
        .unwrap();
        let res = store.dispatch_surface_op(&state, "surface_share", &req, None).unwrap();
        let serialized = res.to_string();

        assert_eq!(res["ok"], true);
        assert_eq!(res["reach_scope"], "loopback");
        assert_eq!(res["allow_default_copy_link"], false);
        assert_eq!(res["transport_id"], "loopback_this_mac_only");
        assert!(res["public_url"].is_null(), "loopback must never emit public_url: {res}");
        assert!(
            res["plain_status"]
                .as_str()
                .unwrap_or("")
                .contains("This Mac only"),
            "unexpected plain_status: {res}"
        );
        assert!(
            !serialized.contains("127.0.0.1:8765/surface-signal"),
            "legacy 404 sham leaked: {serialized}"
        );
        assert!(
            !serialized.contains("?token="),
            "query token leaked: {serialized}"
        );
        let _ = fs::remove_dir_all(&dir);
    }

    /// Until now xDive's server took the link when somebody's own didn't answer, or when only its address was given, and nobody said so.
    #[test]
    fn a_server_of_ones_own_is_the_only_one_asked() {
        let dir = temp_test_dir("own-server");
        let asked = Arc::new(Mutex::new(Vec::<String>::new()));
        let seen = asked.clone();
        let probe: ProbeFn = Arc::new(move |origin, _, _| {
            seen.lock().unwrap().push(origin.to_string());
            ProbeOutcome { ok: !origin.contains("away"), status: 200, latency_ms: 1, reason: "TEST".to_string() }
        });
        let store = SurfacesPartyStore::with_test_transports_and_probe(&dir, &[repo_root()], default_share_transports(), probe);
        for (address, scope) in [("https://away.example.com", "loopback"), ("http://192.168.1.5:8787", "lan"), ("https://share.example.com", "global")] {
            assert_eq!(store.resolve_reachability(None, Some(address), false).unwrap().0.reach_scope, scope, "{address}");
        }
        assert_eq!(store.resolve_reachability(None, Some("  "), false).unwrap().0.route_id, "managed_goxdive_rendezvous");
        assert_eq!(*asked.lock().unwrap(), ["https://away.example.com", "http://192.168.1.5:8787", "https://share.example.com", "https://join.goxdive.com"]);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn h3_synthetic_data_route_selected_without_recompilation() {
        let dir = temp_test_dir("h3");
        let state = test_state(&dir);
        let custom_transports = json!({
            "schema": "trillion.share-transports.v1",
            "probe_policy": { "decide_once_cache_ttl_ms": 300000, "probe_timeout_ms": 500, "health_path": "/healthz" },
            "reach_scopes": {
                "global": { "id": "global", "plain_status": "Live • Anyone with link can join", "allow_default_copy_link": true, "primary_action": "Copy link" },
                "loopback": { "id": "loopback", "plain_status": "This Mac only — connect internet relay to share remotely", "allow_default_copy_link": false, "primary_action": "Retry connection" }
            },
            "routes": [
                {
                    "id": "synthetic_corp_relay",
                    "priority": 5,
                    "enabled": true,
                    "reach_scope": "global",
                    "kind": "custom_enterprise_mesh",
                    "origin": "https://corp-relay.example.test",
                    "label": "Synthetic Corp Relay"
                },
                {
                    "id": "managed_goxdive_rendezvous",
                    "priority": 10,
                    "enabled": true,
                    "reach_scope": "global",
                    "kind": "https_rendezvous",
                    "origin": "https://join.goxdive.com",
                    "label": "Managed global relay"
                }
            ]
        });

        let probe: ProbeFn = Arc::new(|origin, _, _| ProbeOutcome {
            ok: origin == "https://corp-relay.example.test",
            status: if origin == "https://corp-relay.example.test" { 200 } else { 503 },
            latency_ms: 4,
            reason: "OK".to_string(),
        });

        let store = SurfacesPartyStore::with_test_transports_and_probe(
            &dir,
            &[repo_root()],
            custom_transports,
            probe,
        );

        let res = store
            .dispatch_surface_op(&state, "surface_routes", &Map::new(), None)
            .unwrap();
        assert_eq!(res["transport_id"], "synthetic_corp_relay");
        assert_eq!(res["reach_scope"], "global");
        assert_eq!(res["allow_default_copy_link"], true);
        assert_eq!(res["origin"], "https://corp-relay.example.test");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn h10_decide_once_cache_probes_exactly_once_over_100_surface_list_calls() {
        let dir = temp_test_dir("h10");
        let state = test_state(&dir);
        let hits = Arc::new(AtomicUsize::new(0));
        let hits_clone = Arc::clone(&hits);
        let transports = json!({
            "schema": "trillion.share-transports.v1",
            "probe_policy": { "decide_once_cache_ttl_ms": 300000, "probe_timeout_ms": 500, "health_path": "/healthz" },
            "reach_scopes": {
                "global": { "id": "global", "plain_status": "Live • Anyone with link can join", "allow_default_copy_link": true, "primary_action": "Copy link" },
                "loopback": { "id": "loopback", "plain_status": "This Mac only — connect internet relay to share remotely", "allow_default_copy_link": false, "primary_action": "Retry connection" }
            },
            "routes": [
                {
                    "id": "managed_goxdive_rendezvous",
                    "priority": 10,
                    "enabled": true,
                    "reach_scope": "global",
                    "kind": "https_rendezvous",
                    "origin": "https://join.goxdive.com",
                    "label": "Managed global relay"
                }
            ]
        });
        let probe: ProbeFn = Arc::new(move |_, _, _| {
            hits_clone.fetch_add(1, Ordering::SeqCst);
            ProbeOutcome {
                ok: true,
                status: 200,
                latency_ms: 2,
                reason: "OK".to_string(),
            }
        });
        let store = SurfacesPartyStore::with_test_transports_and_probe(
            &dir,
            &[repo_root()],
            transports,
            probe,
        );

        for _ in 0..100 {
            let listed = store
                .dispatch_surface_op(&state, "surface_list", &Map::new(), None)
                .unwrap();
            assert_eq!(listed["reach_scope"], "global");
        }
        assert_eq!(hits.load(Ordering::SeqCst), 1, "Decide-Once must probe exactly once");

        let mut force_req = Map::new();
        force_req.insert("force_probe".to_string(), Value::Bool(true));
        let _ = store.dispatch_surface_op(&state, "surface_list", &force_req, None).unwrap();
        assert_eq!(hits.load(Ordering::SeqCst), 2, "force_probe invalidates cache once");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn real_signal_server_mint_fragment_e2ee_and_delete_410_revocation() {
        let dir = temp_test_dir("signal_e2e");
        let root = repo_root();
        let script = locate_signal_server_script(&[root.clone()]);
        if script.is_none() || Command::new("node").arg("-v").output().is_err() {
            let _ = fs::remove_dir_all(&dir);
            return;
        }

        let (mut child, server_url) =
            spawn_ephemeral_signal_server(&[root.clone()])
                .expect("spawn ephemeral signal_server.mjs");

        let state = test_state(&dir);
        let blackhole: ProbeFn = Arc::new(|_, _, _| ProbeOutcome {
            ok: false,
            status: 0,
            latency_ms: 1,
            reason: "OFFLINE".to_string(),
        });
        let store = SurfacesPartyStore::with_test_transports_and_probe(
            &dir,
            &[root],
            default_share_transports(),
            blackhole,
        );

        let req: Map<String, Value> = serde_json::from_value(json!({
            "host_actor": "host-mac",
            "peer_actor": "link",
            "peer_acl": "draw",
            "signal_url": server_url,
            "surfaces": [{
                "surface_id": "surf-main-display",
                "kind": "display",
                "title": "Main Display",
                "width": 1440,
                "height": 900,
                "acl_mode": "draw"
            }]
        }))
        .unwrap();

        let shared = store.dispatch_surface_op(&state, "surface_share", &req, None).unwrap();
        assert_eq!(shared["ok"], true);
        assert_eq!(shared["remote_backed"], true);
        // Loopback origin is strictly classified loopback even when live!
        assert_eq!(shared["reach_scope"], "loopback");
        assert_eq!(shared["allow_default_copy_link"], false);
        let room_id = shared["room_id"].as_str().unwrap().to_string();
        let peer_token = shared["invites"]["link"]["token"].as_str().unwrap().to_string();
        let join_url = shared["invites"]["link"]["join_url"].as_str().unwrap().to_string();
        assert!(join_url.contains(&format!("/r/{room_id}#t=")), "expected fragment #t=: {join_url}");
        assert!(join_url.contains("&k="), "expected local E2EE #k=: {join_url}");
        assert!(!join_url.contains("?token="), "forbidden query token: {join_url}");

        // Snapshot works with Bearer token while active
        let snap_url = format!("{server_url}/rooms/{room_id}/snapshot");
        let (st_active, snap_body) = http_json_request("GET", &snap_url, Some(&peer_token), None, 2_000).unwrap();
        assert_eq!(st_active, 200, "active snapshot failed: {snap_body}");

        // Gate H7: surface_revoke / surface_stop calls DELETE /rooms/:id -> 410 Gone in <500 ms
        let t0 = now_unix_ms();
        let stopped = store.dispatch_surface_op(&state, "surface_revoke", &Map::new(), None).unwrap();
        let elapsed_ms = now_unix_ms().saturating_sub(t0);
        assert_eq!(stopped["stopped"], true);
        assert_eq!(stopped["revoked"], true);
        assert_eq!(stopped["relay_revoked"], true);
        assert_eq!(stopped["relay_status"], 200);
        assert!(elapsed_ms < 500, "revocation took {elapsed_ms}ms (>= 500ms)");

        let (st_after, _) = http_json_request("GET", &snap_url, Some(&peer_token), None, 2_000).unwrap();
        assert_eq!(st_after, 410, "revoked room must return 410 Gone");

        let viewer_url = format!("{server_url}/r/{room_id}");
        let (st_viewer, _) = http_json_request("GET", &viewer_url, None, None, 2_000).unwrap();
        assert_eq!(st_viewer, 410, "revoked viewer route must return 410 Gone");

        let _ = child.kill();
        let _ = child.wait();
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn multi_room_surfaces_party_coexist_independently() {
        let dir = std::env::temp_dir().join(format!(
            "xdive-multi-room-test-{}",
            now_unix_ms()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let cfg = crate::state::ServiceConfig {
            auto_approve_rules_path: dir.join("auto-approve-rules.json"),
            enable_native_engines: false,
            ..Default::default()
        };
        let state = ServiceState::new(cfg);
        let store = SurfacesPartyStore::new(&dir, &[]);

        let r1_req = json!({ "room_id": "room-alpha", "spawn_local_signal": false })
            .as_object()
            .unwrap()
            .clone();
        let r1 = store
            .dispatch_surface_op(&state, "surface_share", &r1_req, None)
            .expect("create room-alpha");
        assert_eq!(r1["room_id"], "room-alpha");

        let r2_req = json!({ "room_id": "room-beta", "spawn_local_signal": false })
            .as_object()
            .unwrap()
            .clone();
        let r2 = store
            .dispatch_surface_op(&state, "surface_share", &r2_req, None)
            .expect("create room-beta");
        assert_eq!(r2["room_id"], "room-beta");

        let (_, rooms_before) = store.list_rooms();
        let ids_before: Vec<&str> = rooms_before
            .iter()
            .filter_map(|r| r.get("id").and_then(|v| v.as_str()))
            .collect();
        assert!(ids_before.contains(&"main"));
        assert!(ids_before.contains(&"room-alpha"));
        assert!(ids_before.contains(&"room-beta"));

        // Stop room 1 (room-alpha) and verify room 2 (room-beta) remains live!
        let stop_req = json!({ "room_id": "room-alpha" })
            .as_object()
            .unwrap()
            .clone();
        let stopped = store
            .dispatch_surface_op(&state, "surface_stop", &stop_req, None)
            .expect("stop room-alpha");
        assert_eq!(stopped["stopped"], true);
        assert_eq!(stopped["room_id"], "room-alpha");

        let list1 = store
            .dispatch_surface_op(&state, "surface_list", &stop_req, None)
            .expect("list room-alpha");
        assert_eq!(list1["active"], false);

        let list2_req = json!({ "room_id": "room-beta" })
            .as_object()
            .unwrap()
            .clone();
        let list2 = store
            .dispatch_surface_op(&state, "surface_list", &list2_req, None)
            .expect("list room-beta");
        assert_eq!(list2["active"], true);
        assert_eq!(list2["room_id"], "room-beta");

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_quiet_schedule_applies_to_the_owners_room_only() {
        let dir = temp_test_dir("quiet");
        let state = ServiceState::new(ServiceConfig { enable_native_engines: false, ..Default::default() });
        let store = SurfacesPartyStore::new(&dir, &[]);
        let ask = |op: &str, req: Value| {
            store.dispatch_party_or_drop_op(&state, op, req.as_object().unwrap(), None).unwrap()
        };
        ask("party_set_mode", json!({ "actor_id": OWNER, "mode": "open" }));
        let status = json!({ "actor_id": OWNER });
        assert_eq!(ask("party_status", status.clone())["effective_posture"], "open");

        let all = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"];
        let save = |enabled: bool| {
            let window = json!({ "days": all, "start_hhmm": "00:00", "end_hhmm": "00:00", "posture": "out_of_office", "enabled": enabled });
            fs::write(dir.join("chimes-schedules.json"), json!({ "schedules": [window] }).to_string()).unwrap();
        };
        save(true);
        let now = ask("party_status", status.clone());
        assert_eq!(now["configured_posture"], "open");
        assert_eq!(now["effective_posture"], "dnd");
        assert_eq!(ask("party_set_mode", json!({ "actor_id": OWNER, "mode": "open" }))["effective_posture"], "dnd");
        let knock = json!({ "from_actor_id": "actor:guest", "to_actor_id": OWNER });
        assert_eq!(ask("party_knock", knock.clone())["knock"]["status"], "refused");
        assert_eq!(ask("party_status", json!({ "actor_id": "actor:guest" }))["effective_posture"], "knock");
        save(false);
        assert_eq!(ask("party_status", status)["effective_posture"], "open", "it ends with the window");
        assert_eq!(ask("party_knock", knock)["knock"]["status"], "pending");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_window_past_midnight_belongs_to_the_day_it_started() {
        let dir = temp_test_dir("window");
        let file = dir.join("chimes-schedules.json");
        let friday = json!({ "days": ["fri"], "start_hhmm": "22:00", "end_hhmm": "08:00", "posture": "dnd", "enabled": true });
        fs::write(&file, json!({ "schedules": [friday] }).to_string()).unwrap();
        let on = |weekday, hour: i64| !owner_windows_now(&file, (weekday, hour * 60)).is_empty();
        assert!(on(5, 23) && on(6, 7));
        assert!(!on(6, 8) && !on(6, 23) && !on(5, 7));
        assert!(owner_windows_now(&dir.join("missing.json"), (5, 1400)).is_empty());
        let (weekday, minute) = local_now();
        let clock = Command::new("/bin/date").arg("+%w %H %M").output().unwrap();
        let clock: Vec<i64> = String::from_utf8_lossy(&clock.stdout).split_whitespace().map(|n| n.parse().unwrap()).collect();
        assert_eq!(weekday as i64, clock[0]);
        assert!((clock[1] * 60 + clock[2] - minute).abs() <= 1 || minute == 1439, "{minute} is not {clock:?}");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_knock_waits_as_a_card_the_owner_answers() {
        let dir = temp_test_dir("knock-card");
        let state = ServiceState::new(ServiceConfig {
            auto_approve_rules_path: dir.join("auto-approve-rules.json"),
            enable_native_engines: false,
            ..Default::default()
        });
        let ask = |op: &str, req: Value, client: Option<&str>| {
            state.surfaces_party().dispatch_party_or_drop_op(&state, op, req.as_object().unwrap(), client)
        };
        let knock = || {
            let req = json!({ "to_actor_id": OWNER, "note": "to show you the draft" });
            let reply = ask("party_knock", req, Some("guest")).unwrap();
            reply["knock"]["knock_id"].as_str().unwrap().to_string()
        };
        let status = |id: &str| state.surfaces_party().inner.lock().unwrap().party.knocks[id]["status"].clone();
        let waiting = || state.list_decisions(Some("pending"))["decisions"].as_array().unwrap().clone();

        let id = knock();
        assert_eq!(waiting()[0]["decision_id"], id.as_str());
        assert_eq!(waiting()[0]["title"], "guest wants to join your room");
        assert_eq!(waiting()[0]["summary"], "to show you the draft");
        let own = ask("party_respond", json!({ "knock_id": id, "accept": true, "responded_by": OWNER }), Some("guest"));
        assert!(matches!(own, Err(ServiceError::Forbidden(_))), "answered its own knock");
        assert_eq!(status(&id), "pending");

        // A name supplied by a client is never authority over the owner's room.
        let open = ask("party_set_mode", json!({ "mode": "open" }), Some(OWNER));
        let admit = ask("party_respond", json!({ "knock_id": id, "accept": true }), Some(OWNER));
        assert!(matches!(open, Err(ServiceError::Forbidden(_))));
        assert!(matches!(admit, Err(ServiceError::Forbidden(_))));
        assert_eq!((status(&id), waiting().len()), (json!("pending"), 1));

        // An AI on this Mac may turn somebody away for the owner. Letting them in is the owner's own answer.
        let by_ai = ask("party_respond", json!({ "knock_id": id, "accept": true, "responded_by": OWNER }), Some("mcp_rust_1a_501"));
        assert!(matches!(by_ai, Err(ServiceError::Forbidden(_))), "an AI let somebody in");
        assert_eq!((status(&id), waiting().len()), (json!("pending"), 1));
        for (mode, may) in [("open", false), ("lock", true), ("knock", true)] {
            let set = ask("party_set_mode", json!({ "actor_id": OWNER, "mode": mode }), Some("mcp_rust_1a_501"));
            assert_eq!(set.is_ok(), may, "an AI sets the owner's room to {mode}");
        }
        assert!(ask("party_set_mode", json!({ "mode": "open" }), Some("mcp_rust_1a_501")).is_ok(), "its own room is its own");
        let typo = ask("party_set_mode", json!({ "mode": "opne" }), Some("mcp_rust_1a_501")).unwrap_err().message().to_string();
        assert!(["opne", "open", "knock", "dnd", "lock"].iter().all(|word| typo.contains(word)), "{typo}");
        assert!(ask("party_set_mode", json!({ "mode": "busy" }), Some("mcp_rust_1a_501")).is_ok(), "another word for dnd");

        // Only whom it was left for says that it arrived, and no AI says for them that they are free.
        let left = ask("drop_send", json!({ "from_actor_id": OWNER, "to_actor_id": OWNER, "payload_kind": "note", "recipient_posture": "open" }), Some("mcp_rust_1a_501")).unwrap();
        assert_eq!(left["drop"]["delivered_channel"], "inbox", "{left}");
        let got = |by: Value, client| ask("drop_ack", json!({ "drop_id": left["drop_id"], "actor_id": by }), client);
        assert!(matches!(got(json!(OWNER), Some("mcp_rust_1a_501")), Err(ServiceError::Forbidden(_))), "an AI answered for the owner");
        assert!(matches!(got(json!("guest"), None), Err(ServiceError::Forbidden(_))));
        assert_eq!(got(json!(OWNER), None).unwrap()["drop"]["acked"], true);
        let to_ai = ask("drop_send", json!({ "from_actor_id": "mcp_rust_1a_501", "to_actor_id": "mcp_rust_1a_501", "payload_kind": "note" }), None).unwrap();
        assert!(ask("drop_ack", json!({ "drop_id": to_ai["drop_id"] }), Some("mcp_other_2b_502")).is_err());
        assert!(ask("drop_ack", json!({ "drop_id": to_ai["drop_id"] }), Some("mcp_rust_1a_501")).is_ok());

        let done = state.decision_respond(&id, "accept", None, None, None).unwrap();
        assert_eq!(done["execution"]["ok"], true, "{done}");
        assert_eq!(status(&id), "accepted");
        assert!(waiting().is_empty());

        let id = knock();
        state.decision_respond(&id, "decline", None, None, None).unwrap();
        assert_eq!(status(&id), "declined");

        let id = knock();
        ask("party_respond", json!({ "knock_id": id, "accept": false }), Some("another")).unwrap();
        assert!(waiting().is_empty(), "a card stays for a knock that was answered");
        let _ = fs::remove_dir_all(&dir);
    }

    /// Against the real relay code: every link for a friend names the host's key, and a file that holds none is left out.
    #[test]
    fn a_friends_link_names_the_host_by_the_key_the_app_keeps() {
        let dir = temp_test_dir("host-proof");
        let state = test_state(&dir);
        let store = SurfacesPartyStore::new(&dir, &[repo_root()]);
        let (mut relay, origin) = spawn_ephemeral_signal_server(&[repo_root()]).unwrap();
        let ask = |op: &str, req: Value| store.dispatch_surface_op(&state, op, req.as_object().unwrap(), None).unwrap();
        let links = || {
            let share = ask("surface_share", json!({ "signal_url": origin, "peer_actor": "link", "ttl_seconds": 3600 }));
            let joined = ask("surface_join", json!({ "actor_id": "actor:friend", "acl_mode": "draw" }));
            let host = store.inner.lock().unwrap().rooms[share["room_id"].as_str().unwrap()].host_url.clone();
            [share["invites"]["link"]["join_url"].as_str().unwrap().to_string(), joined["join_url"].as_str().unwrap().to_string(), host]
        };
        let print = "EzB7iS9YA-oP4ZohenEPB_a3Luym5js6caJg8dPvVCA";
        for (kept, named) in [(None, false), (Some(json!({ "fingerprint": "x&m=host" })), false), (Some(json!({ "saved": "", "fingerprint": print })), true)] {
            if let Some(kept) = kept {
                fs::write(dir.join("room-person-key.json"), kept.to_string()).unwrap();
            }
            let [first, invited, host] = links();
            for link in [first, invited] {
                assert_eq!(link.ends_with(&format!("&f={print}")), named);
                assert_eq!(link.contains("&f="), named);
            }
            assert!(!host.contains("&f="));
        }
        let _ = relay.kill();
        let _ = fs::remove_dir_all(&dir);
    }

    /// Against the real relay code, started on this computer.
    /// The owner's overlay reports what it shows, and the service seals and sends it. Each kind is opened
    /// with the room key and checked. A friend's item, a view-only item, and anything with no share go nowhere.
    #[test]
    fn room_item_local_goes_out_once_with_the_right_event_and_friends_never() {
        use surface_bridge_engine::room_crypto::{open_envelope, RoomDataKey};
        let dir = temp_test_dir("item-local");
        let state = test_state(&dir);
        let store = SurfacesPartyStore::new(&dir, &[repo_root()]);
        let (mut relay, origin) = spawn_ephemeral_signal_server(&[repo_root()]).unwrap();
        let ask = |op: &str, req: Value| store.dispatch_surface_op(&state, op, req.as_object().unwrap(), None);
        let (tx, rx) = std::sync::mpsc::channel::<String>();
        store.attach_app_link("sess-1", tx);

        // No share on: nothing is sent.
        let none = store.room_item_local(&json!({ "room_id": "room-none", "origin": "owner", "event": {
            "kind": "circle", "surface_id": "s1", "actor_id": "actor:ai-1", "u": 0.3, "v": 0.3, "radius_norm": 0.02, "item_id": "X" } })).unwrap();
        assert_eq!(none["sent"], false);
        assert!(rx.try_iter().next().is_none(), "with no share on, nothing may be sent");

        let share = ask("surface_share", json!({
            "signal_url": origin, "peer_actor": "link", "ttl_seconds": 3600,
            "surfaces": [{ "surface_id": "s1", "kind": "display", "title": "Screen", "width": 1440, "height": 900 }],
        })).unwrap();
        let room_id = share["room_id"].as_str().unwrap().to_string();
        ask("surface_join", json!({ "actor_id": "actor:friend", "acl_mode": "draw" })).unwrap();
        let key = RoomDataKey::derive(&store.inner.lock().unwrap().rooms[&room_id].e2ee_key, &room_id).unwrap();
        let send = |event: Value| store.room_item_local(&json!({ "room_id": room_id, "origin": "owner", "event": event }));
        let frames = || -> Vec<Value> {
            rx.try_iter().map(|raw| serde_json::from_str::<Value>(&raw).unwrap())
                .filter(|f| f["type"] == "room.message.out").collect()
        };
        let opened = |frame: &Value| -> Value {
            let wire: Value = serde_json::from_str(frame["data"]["payload"].as_str().unwrap()).unwrap();
            open_envelope(&key, &wire["envelope"]).unwrap()
        };

        // Drawing, sticker (words are kept), erase, clear, and a point that carries a label it must not send.
        let drawing = send(json!({ "kind": "circle", "surface_id": "s1", "actor_id": "actor:ai-1", "u": 0.3, "v": 0.3, "radius_norm": 0.02, "item_id": "D" })).unwrap();
        assert_eq!(drawing["sent"], true);
        let f = frames();
        assert_eq!(f.len(), 1, "one drawing, one frame: {f:?}");
        assert_eq!(f[0]["data"]["from_actor"], "actor:ai-1");
        assert_eq!(opened(&f[0])["event"]["kind"], "circle");

        send(json!({ "kind": "label", "surface_id": "s1", "actor_id": "actor:ai-1", "u": 0.5, "v": 0.5, "text": "Ship it", "item_id": "S" })).unwrap();
        let f = frames();
        assert_eq!(f.len(), 1);
        assert_eq!(opened(&f[0])["event"]["text"], "Ship it", "a sticker's words go out");

        send(json!({ "kind": "erase", "surface_id": "s1", "actor_id": "actor:ai-1", "u": 0.3, "v": 0.3, "item_id": "D" })).unwrap();
        let f = frames();
        assert_eq!(f.len(), 1);
        assert_eq!(opened(&f[0])["event"]["kind"], "erase");

        send(json!({ "kind": "clear", "surface_id": "s1", "actor_id": "actor:ai-1", "u": 0.5, "v": 0.5 })).unwrap();
        assert_eq!(frames().len(), 1, "clear goes out once");

        send(json!({ "kind": "cursor", "surface_id": "s1", "actor_id": "actor:ai-1", "u": 0.6, "v": 0.4,
            "label": "Send", "text": "hunter2", "title": "Mail", "did": { "what": "clicks", "run": 3 } })).unwrap();
        let f = frames();
        assert_eq!(f.len(), 1);
        assert_eq!(f[0]["data"]["lane"], "cursor");
        let plain = opened(&f[0]);
        assert!(plain["event"].get("label").is_none() && plain["event"].get("text").is_none() && plain["event"].get("title").is_none(),
            "a click sends its position only: {plain}");
        assert_eq!(plain["event"]["did"], json!({ "what": "clicks", "run": 3 }), "and that it was a click");

        // A friend's item never goes out, whatever id it carries.
        let friend = send(json!({ "kind": "circle", "surface_id": "s1", "actor_id": "actor:friend", "u": 0.3, "v": 0.3, "radius_norm": 0.02, "item_id": "F" }));
        assert!(matches!(friend, Err(ServiceError::Forbidden(_))), "a friend's item must be refused: {friend:?}");
        let not_owner = store.room_item_local(&json!({ "room_id": room_id, "origin": "friend", "event": {
            "kind": "circle", "surface_id": "s1", "actor_id": "actor:ai-1", "u": 0.3, "v": 0.3, "radius_norm": 0.02, "item_id": "G" } }));
        assert!(matches!(not_owner, Err(ServiceError::Forbidden(_))));
        assert!(frames().is_empty(), "a friend's item produced a frame");

        let _ = relay.kill();
        let _ = relay.wait();
        let _ = fs::remove_dir_all(&dir);
    }

    /// A friend's cursor reaches the owner's app as `room.cursor.show` (checked sender, not a placed item),
    /// nothing a friend sends goes back out, a friend cannot move the owner's AI by using its id, and leaving,
    /// removal or the share ending forgets the cursor.
    #[test]
    fn a_friends_cursor_is_a_frame_and_nothing_a_friend_sends_goes_back_out() {
        use surface_bridge_engine::room_crypto::{EnvelopeSealer, RoomDataKey};
        let dir = temp_test_dir("friend-cursor");
        let state = test_state(&dir);
        let store = SurfacesPartyStore::new(&dir, &[repo_root()]);
        let (mut relay, origin) = spawn_ephemeral_signal_server(&[repo_root()]).unwrap();
        let ask = |op: &str, req: Value| store.dispatch_surface_op(&state, op, req.as_object().unwrap(), None);
        let share = ask("surface_share", json!({
            "signal_url": origin, "peer_actor": "link", "ttl_seconds": 3600,
            "surfaces": [{ "surface_id": "s1", "kind": "display", "title": "Screen", "width": 1440, "height": 900 }],
        })).unwrap();
        let room_id = share["room_id"].as_str().unwrap().to_string();
        ask("surface_join", json!({ "actor_id": "actor:friend", "acl_mode": "draw" })).unwrap();
        let e2ee_key = store.inner.lock().unwrap().rooms[&room_id].e2ee_key.clone();
        let mut sealer = EnvelopeSealer::new(RoomDataKey::derive(&e2ee_key, &room_id).unwrap());
        let (tx, rx) = std::sync::mpsc::channel::<String>();
        store.attach_app_link("sess-1", tx);
        let frames = || -> Vec<Value> {
            rx.try_iter().map(|raw| serde_json::from_str::<Value>(&raw).unwrap()).collect()
        };
        let send = |sealer: &mut EnvelopeSealer, actor: &str, event: Value| {
            let plain = json!({ "type": "overlay.event", "event": event });
            let payload = sealer.seal_text("s1", actor, &plain).unwrap();
            store.room_message_in(&state, &json!({ "room_id": room_id, "from_actor": "actor:friend", "payload": payload }))
        };

        // The friend's cursor: one frame, to the app, naming the checked sender.
        send(&mut sealer, "actor:friend", json!({ "kind": "cursor", "u": 0.5, "v": 0.25, "surface_id": "s1",
            "actor_id": "actor:friend", "display_name": "Sam", "color": "#FF0000" })).unwrap();
        let f = frames();
        let shows: Vec<&Value> = f.iter().filter(|x| x["type"] == "room.cursor.show").collect();
        assert_eq!(shows.len(), 1, "one cursor frame: {f:?}");
        assert_eq!(shows[0]["data"]["whose"], "actor:friend");
        assert_eq!(shows[0]["data"]["is_person"], true);
        assert_eq!(shows[0]["data"]["gone"], false);
        assert_eq!(shows[0]["data"]["colour"], "#FF0000");
        assert!(f.iter().all(|x| x["type"] != "room.message.out"), "a friend's cursor went back out: {f:?}");

        // A friend cannot move the owner's AI by using its id: the sealed item's actor must be the sender.
        let spoof = send(&mut sealer, "actor:friend", json!({ "kind": "cursor", "u": 0.1, "v": 0.1, "surface_id": "s1",
            "actor_id": "ai-claude", "display_name": "Claude" }));
        assert!(spoof.is_err(), "a friend used the owner's AI id");
        assert!(frames().iter().all(|x| x["type"] != "room.cursor.show" || x["data"]["whose"] == "actor:friend"));

        // The pointer leaves the shared picture: the friend's cursor is told it is gone.
        send(&mut sealer, "actor:friend", json!({ "kind": "cursor", "u": 0.5, "v": 0.25, "surface_id": "s1",
            "actor_id": "actor:friend", "gone": true })).unwrap();
        let f = frames();
        assert!(f.iter().any(|x| x["type"] == "room.cursor.show" && x["data"]["gone"] == true), "{f:?}");

        // Leaving forgets the friend.
        store.room_person_left(&json!({ "room_id": room_id, "actor_id": "actor:friend", "removed": false })).unwrap();
        let f = frames();
        assert!(f.iter().any(|x| x["type"] == "room.cursor.forget" && x["data"]["whose"] == "actor:friend"), "{f:?}");

        // The share ends: every friend whose cursor is shown is forgotten.
        send(&mut sealer, "actor:friend", json!({ "kind": "cursor", "u": 0.4, "v": 0.4, "surface_id": "s1",
            "actor_id": "actor:friend" })).unwrap();
        frames();
        ask("surface_stop", json!({ "room_id": room_id })).unwrap();
        let f = frames();
        assert!(f.iter().any(|x| x["type"] == "room.cursor.forget" && x["data"]["whose"] == "actor:friend"), "{f:?}");

        let _ = relay.kill();
        let _ = relay.wait();
        let _ = fs::remove_dir_all(&dir);
    }

    /// The app drops and comes back: it is sent each drawing still on screen, and no erased one.
    /// Two drawings are made while the app is away, then one is erased: exactly one arrives on attach.
    #[test]
    fn a_reconnecting_app_is_sent_the_drawings_still_on_screen_and_only_those() {
        let dir = temp_test_dir("reattach");
        let state = test_state(&dir);
        let store = SurfacesPartyStore::new(&dir, &[repo_root()]);
        let (mut relay, origin) = spawn_ephemeral_signal_server(&[repo_root()]).unwrap();
        let ask = |op: &str, req: Value| store.dispatch_surface_op(&state, op, req.as_object().unwrap(), None);
        ask("surface_share", json!({
            "signal_url": origin, "peer_actor": "link", "ttl_seconds": 3600,
            "surfaces": [{ "surface_id": "s1", "kind": "display", "title": "Screen", "width": 1440, "height": 900 }],
        })).unwrap();

        // No app is attached: the drawings are still remembered for the app's return.
        let room_id = store.inner.lock().unwrap().rooms.keys().next().unwrap().clone();
        let draw = |item: &str, kind: &str| store.room_item_local(&json!({
            "room_id": room_id, "origin": "owner", "event": {
                "kind": kind, "surface_id": "s1", "actor_id": "actor:ai-1", "u": 0.3, "v": 0.3,
                "radius_norm": 0.02, "item_id": item } }));
        draw("A", "circle").unwrap();
        draw("B", "circle").unwrap();
        draw("A", "erase").unwrap();

        let (tx, rx) = std::sync::mpsc::channel::<String>();
        store.attach_app_link("sess-1", tx);
        let sent: Vec<Value> = rx.try_iter().map(|raw| serde_json::from_str(&raw).unwrap()).collect();
        let outs: Vec<&Value> = sent.iter().filter(|f| f["type"] == "room.message.out").collect();
        assert_eq!(outs.len(), 1, "exactly one drawing still on screen should arrive: {sent:?}");
        assert_eq!(outs[0]["data"]["lane"], "control");
        assert_eq!(outs[0]["data"]["from_actor"], "actor:ai-1");
        assert!(outs[0]["data"]["to_actor"].is_null());

        let _ = relay.kill();
        let _ = relay.wait();
        let _ = fs::remove_dir_all(&dir);
    }

    /// Someone invited after the room opened is in its roster, and a changed permission reaches the
    /// bridge. Both go through the real operations: `surface_join`, `surface_acl`, and `room.message.in`.
    #[test]
    fn a_person_invited_later_can_draw_and_a_changed_permission_arrives() {
        use surface_bridge_engine::room_crypto::{EnvelopeSealer, RoomDataKey};
        let dir = temp_test_dir("late-invite");
        let state = test_state(&dir);
        let store = SurfacesPartyStore::new(&dir, &[repo_root()]);
        let (mut relay, origin) = spawn_ephemeral_signal_server(&[repo_root()]).unwrap();
        let ask = |op: &str, req: Value| store.dispatch_surface_op(&state, op, req.as_object().unwrap(), None);
        let share = ask("surface_share", json!({
            "signal_url": origin, "peer_actor": "link", "ttl_seconds": 3600,
            "surfaces": [{ "surface_id": "s1", "kind": "display", "title": "Screen", "width": 1440, "height": 900 }],
        })).unwrap();
        let room_id = share["room_id"].as_str().unwrap().to_string();

        // Invited after the room opened, through the same operation the share sheet uses.
        ask("surface_join", json!({ "actor_id": "actor:late", "acl_mode": "draw" })).unwrap();
        let e2ee_key = store.inner.lock().unwrap().rooms[&room_id].e2ee_key.clone();
        let mut sealer = EnvelopeSealer::new(RoomDataKey::derive(&e2ee_key, &room_id).unwrap());
        let sealed = |sealer: &mut EnvelopeSealer| {
            let plain = json!({ "type": "overlay.event", "event": {
                "kind": "circle", "u": 0.5, "v": 0.5, "radius_norm": 0.05,
                "surface_id": "s1", "actor_id": "actor:late", "item_id": "late-1" } });
            sealer.seal_text("s1", "actor:late", &plain).unwrap()
        };
        let message = |payload: String| store.room_message_in(&state, &json!({
            "room_id": room_id, "from_actor": "actor:late", "payload": payload,
        }));
        assert!(message(sealed(&mut sealer)).is_ok(), "a person invited after the room opened must be let in");

        // Permission changed to view: the same kind of item is refused at once.
        ask("surface_acl", json!({ "actor_id": "actor:late", "acl_mode": "view" })).unwrap();
        let refused = message(sealed(&mut sealer));
        assert!(matches!(refused, Err(ServiceError::Forbidden(_))), "a view-only person drew: {refused:?}");

        let _ = relay.kill();
        let _ = relay.wait();
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn stopping_one_person_ends_their_access_and_a_share_ends_on_time() {
        let dir = temp_test_dir("remove-one");
        let state = test_state(&dir);
        let store = SurfacesPartyStore::new(&dir, &[repo_root()]);
        let (mut relay, origin) = spawn_ephemeral_signal_server(&[repo_root()]).unwrap();
        assert!(origin.starts_with("http://127.0.0.1:"), "{origin}");
        let ask = |op: &str, req: Value| store.dispatch_surface_op(&state, op, req.as_object().unwrap(), None);
        let opens = |token: &Value, room: &Value| {
            let url = format!("{origin}/rooms/{}/snapshot", room.as_str().unwrap());
            http_json_request("GET", &url, token.as_str(), None, 3_000).unwrap().0
        };
        // Not allowed is 403; an allowed but empty drawing is a different answer.
        let may_draw = |token: &Value, room: &Value| {
            let url = format!("{origin}/rooms/{}/draw", room.as_str().unwrap());
            http_json_request("POST", &url, token.as_str(), Some(&json!({ "surface_id": "s1", "kind": "stroke" })), 3_000).unwrap().0 != 403
        };
        let claims = |token: &Value| -> Value {
            let body = token.as_str().unwrap().split('.').nth(1).unwrap().replace('-', "+").replace('_', "/");
            let padded = format!("{body}{}", "=".repeat((4 - body.len() % 4) % 4));
            serde_json::from_slice(&crate::voice::session_ws::realtime::ws_client::base64_decode(&padded).unwrap()).unwrap()
        };
        let share = ask("surface_share", json!({
            "signal_url": origin, "peer_actor": "link", "ttl_seconds": 3600,
            "surfaces": [{ "surface_id": "s1", "kind": "display", "title": "Screen", "width": 1440, "height": 900 }],
        })).unwrap();
        let room = share["room_id"].clone();
        for pass in [&share["host_token"], &share["invites"]["link"]["token"]] {
            let c = claims(pass);
            assert_eq!(c["exp"].as_i64().unwrap() - c["iat"].as_i64().unwrap(), 3600, "{c}");
        }
        assert!((share["ends_at_ms"].as_i64().unwrap() - now_unix_ms() - 3_600_000).abs() < 10_000);

        let maya = ask("surface_join", json!({ "actor_id": "actor:maya", "acl_mode": "draw" })).unwrap();
        let sam = ask("surface_join", json!({ "actor_id": "actor:sam", "acl_mode": "draw" })).unwrap();
        assert!(may_draw(&maya["token"], &room));
        let changed = ask("surface_acl", json!({ "actor_id": "actor:maya", "acl_mode": "view" })).unwrap();
        assert_eq!(changed["join_url"], maya["join_url"], "the link stays the same");
        assert!(!may_draw(&maya["token"], &room), "the link kept its old rights");
        assert!(may_draw(&sam["token"], &room));

        let gone = json!({ "target_type": "surface-room", "actor_id": "actor:maya" });
        assert_eq!(ask("share_revoke", gone.clone()).unwrap()["revoked"], true);
        assert_eq!(opens(&maya["token"], &room), 403);
        assert_eq!(opens(&sam["token"], &room), 200);
        assert!(ask("surface_list", json!({})).unwrap()["invites"].get("actor:maya").is_none());

        store.inner.lock().unwrap().rooms.get_mut(room.as_str().unwrap()).unwrap().ends_at_ms = now_unix_ms() - 1;
        assert_eq!(ask("surface_list", json!({})).unwrap()["active"], false, "a share outlived its end");
        assert_eq!(opens(&sam["token"], &room), 410);

        // The relay restarted, or somebody else closed the room: its link is dead.
        let dead = ask("surface_share", json!({ "signal_url": origin, "peer_actor": "link" })).unwrap();
        let closing = format!("{origin}/rooms/{}", dead["room_id"].as_str().unwrap());
        http_json_request("DELETE", &closing, dead["host_token"].as_str(), None, 2_000).unwrap();
        assert_eq!(ask("surface_list", json!({})).unwrap()["active"], false, "a dead link is still handed out");

        ask("surface_share", json!({ "signal_url": origin, "peer_actor": "link" })).unwrap();
        ask("surface_join", json!({ "actor_id": "actor:maya" })).unwrap();
        let _ = relay.kill();
        let _ = relay.wait();
        assert!(ask("share_revoke", gone).is_err(), "said stopped while the relay never heard");
        // The relay was never told, so the caller hears an error, but Maya's access is already gone here.
        assert!(ask("surface_list", json!({})).unwrap()["invites"].get("actor:maya").is_none());
        let _ = fs::remove_dir_all(&dir);
    }

    /// A grant counts only when this Mac stored it, it is on, it has not run out, it names the sender and it is
    /// for the recipient. A made-up grant, one for somebody else, one that ran out and one switched off are each
    /// refused. A real one works, with or without an end, and a name that is not a stored grant is refused.
    #[test]
    fn a_grant_counts_only_when_stored_on_in_time_and_for_this_pair() {
        let dir = temp_test_dir("grant-check");
        let store = SurfacesPartyStore::new(&dir, &[]);
        let mut g = store.inner.lock().unwrap();
        let later = "2999-01-01T00:00:00Z";
        let pass = |owner: &str, peer: &str, on: bool| json!({
            "grant_ref": format!("pgrant:{owner}<-{peer}"), "owner_actor_id": owner,
            "peer_actor_id": peer, "active": on,
        });
        g.party.grants.insert("owner<-friend".into(), pass("owner", "friend", true));
        g.party.grants.insert("owner<-off".into(), pass("owner", "off", false));
        g.rooms.insert("room-1".into(), SharedSurfaceRoom { room_id: "room-1".into(), host_actor: "owner".into(), ..Default::default() });
        let share = |name: &str, principal: &str, on: bool, until: Option<&str>| ShareGrantRecord {
            grant: name.into(), target_type: "surface-room".into(), target_id: "room-1".into(),
            title: String::new(), principals: vec![principal.into()], actor_capabilities: BTreeMap::new(),
            until: until.map(String::from), link_key_digest: None, active: on, created_at: later.into(), updated_at: later.into(),
        };
        g.grants.insert("grant:surface-room:room-1".into(), share("grant:surface-room:room-1", "maya", true, Some(later)));
        g.grants.insert("grant:surface-room:old".into(), share("grant:surface-room:old", "lee", true, Some("2001-01-01T00:00:00Z")));
        g.grants.insert("grant:surface-room:off".into(), share("grant:surface-room:off", "kim", false, Some(later)));
        g.grants.insert("grant:surface-room:open".into(), share("grant:surface-room:open", "pat", true, None));
        g.grants.insert("grant:surface-room:blank".into(), share("grant:surface-room:blank", "ada", true, Some("")));
        g.grants.insert("grant:surface-room:words".into(), share("grant:surface-room:words", "ivy", true, Some("until I stop it")));

        let granted = |sender: &str, recipient: &str, named: Option<Value>| {
            has_valid_party_or_share_grant_locked(&g, sender, recipient, named.as_ref()).0
        };
        assert!(granted("friend", "owner", None), "a real knock grant was refused");
        assert!(granted("maya", "owner", Some(json!("grant:surface-room:room-1"))), "a real share was refused");
        assert!(granted("maya", "owner", Some(json!({ "grant": "grant:surface-room:room-1" }))));
        assert!(granted("pat", "owner", None), "a share with no end was refused");
        assert!(granted("ada", "owner", None), "a share with a blank end was refused");
        assert!(granted("maya", OWNER, None), "every room here is this Mac's owner's, whatever name they host it under");
        // A made-up grant: a caller who writes active and verified names nothing stored.
        assert!(!granted("friend", "owner", Some(json!({ "active": true, "verified": true, "grant": "pgrant:made-up" }))));
        assert!(!granted("maya", "owner", Some(json!("grant:surface-room:nope"))));
        // Somebody else's: the same grant is not for another recipient, and a name does not move it.
        assert!(!granted("friend", "someone-else", None));
        assert!(!granted("maya", "someone-else", None));
        assert!(!granted("friend", "owner", Some(json!("grant:surface-room:room-1"))), "a share named for another sender");
        // One that ran out, one switched off, and an end that is not a time.
        assert!(!granted("lee", "owner", None), "a share that ran out was accepted");
        assert!(!granted("kim", "owner", None), "a share switched off was accepted");
        assert!(!granted("off", "owner", None), "a knock grant switched off was accepted");
        assert!(!granted("ivy", "owner", None), "an end that is not a time was accepted");
        let _ = fs::remove_dir_all(&dir);
    }

    /// A party grant as the installed version writes it to party-state.json still works after the update.
    #[test]
    fn a_party_grant_saved_by_the_installed_version_still_works() {
        let dir = temp_test_dir("grant-old-file");
        let saved = json!({
            "schema_version": "party-state-v1", "rooms": {}, "knocks": {}, "roster": {}, "sessions": {},
            "grants": { "owner<-friend": {
                "grant_ref": "pgrant:owner<-friend", "owner_actor_id": "owner", "peer_actor_id": "friend",
                "grant_scope": "view_draw", "capabilities": ["view", "draw"], "active": true,
                "made_by": "owner", "created_at": "2026-12-01T10:00:00Z",
            } },
        });
        fs::write(dir.join("party-state.json"), saved.to_string()).unwrap();
        let store = SurfacesPartyStore::new(&dir, &[]);
        let g = store.inner.lock().unwrap();
        assert_eq!(has_valid_party_or_share_grant_locked(&g, "friend", "owner", None).1.as_deref(), Some("pgrant:owner<-friend"));
        assert!(!has_valid_party_or_share_grant_locked(&g, "friend", "someone-else", None).0);
        let _ = fs::remove_dir_all(&dir);
    }

    /// `surface_share` forwards a short-lived ethös room pass to `POST /rooms` with the matching `host_actor`,
    /// never echoes or stores the pass, and reports `room_pass_needed` when the server refuses with 403.
    #[test]
    fn surface_share_forwards_room_pass_without_leaking_it() {
        use std::io::{Read, Write};
        use std::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let port = listener.local_addr().unwrap().port();
        let origin = format!("http://127.0.0.1:{port}");
        let seen_bodies: Arc<Mutex<Vec<Value>>> = Arc::new(Mutex::new(Vec::new()));
        let seen_clone = seen_bodies.clone();
        let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stop_clone = stop.clone();
        let handle = std::thread::spawn(move || {
            while !stop_clone.load(Ordering::Relaxed) {
                let mut stream = match listener.accept() {
                    Ok((s, _)) => s,
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(std::time::Duration::from_millis(5));
                        continue;
                    }
                    Err(_) => break,
                };
                let _ = stream.set_nonblocking(false);
                let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(2)));
                let mut raw = Vec::new();
                let mut chunk = [0u8; 4096];
                let mut header_end: Option<usize> = None;
                let mut content_len: usize = 0;
                loop {
                    let n = stream.read(&mut chunk).unwrap_or(0);
                    if n == 0 { break; }
                    raw.extend_from_slice(&chunk[..n]);
                    if header_end.is_none() {
                        if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                            header_end = Some(pos + 4);
                            let h = String::from_utf8_lossy(&raw[..pos]);
                            for line in h.lines() {
                                if let Some((k, v)) = line.split_once(':') {
                                    if k.eq_ignore_ascii_case("content-length") {
                                        content_len = v.trim().parse().unwrap_or(0);
                                    }
                                }
                            }
                        }
                    }
                    if let Some(end) = header_end {
                        if raw.len() >= end + content_len { break; }
                    }
                }
                let end = header_end.unwrap_or(raw.len());
                let header_text = String::from_utf8_lossy(&raw[..end]);
                let body_str = String::from_utf8_lossy(&raw[end..]);
                let parsed: Value = serde_json::from_str(&body_str).unwrap_or(Value::Null);
                let first_line = header_text.lines().next().unwrap_or("");
                let (status, resp_body) = if first_line.starts_with("POST /rooms ") {
                    seen_clone.lock().unwrap().push(parsed.clone());
                    if parsed.get("pass").and_then(|v| v.as_str()).is_some() {
                        ("201 Created", json!({
                            "room_id": "room-ethos-1",
                            "host_token": "htok-1",
                            "invites": { "link": { "token": "ptok-1", "join_url": "https://join.example.test/r/room-ethos-1#t=ptok-1" } }
                        }).to_string())
                    } else {
                        ("403 Forbidden", json!({ "error": "members only", "code": "ROOM_PASS_NEEDED" }).to_string())
                    }
                } else {
                    ("200 OK", json!({ "ok": true, "token": "htok-long" }).to_string())
                };
                let reply = format!(
                    "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                    resp_body.len()
                );
                let _ = stream.write_all(reply.as_bytes());
            }
        });

        let dir = temp_test_dir("ethos-pass-forward");
        let state = ServiceState::new(ServiceConfig { enable_native_engines: false, ..Default::default() });
        let probe: ProbeFn = Arc::new(|_, _, _| ProbeOutcome { ok: false, status: 0, latency_ms: 1, reason: "offline".into() });
        let store = SurfacesPartyStore::with_test_transports_and_probe(&dir, &[], default_share_transports(), probe);
        let secret_pass = "eyJhbGciOiJFUzI1NiJ9.c2VjcmV0LXBhc3M.c2lnbmF0dXJl";

        let req_with_pass: Map<String, Value> = serde_json::from_value(json!({
            "host_actor": "ana-mac",
            "peer_actor": "link",
            "signal_url": origin,
            "room_pass": secret_pass,
        })).unwrap();
        let share_reply = store.dispatch_surface_op(&state, "surface_share", &req_with_pass, None).unwrap();
        assert_eq!(share_reply["ok"], true, "{share_reply}");
        assert_eq!(share_reply["remote_backed"], true, "first share did not hit test server: {share_reply}");
        assert_eq!(share_reply["room_pass_needed"], false, "{share_reply}");
        assert!(!share_reply.to_string().contains(secret_pass), "pass must never be echoed in surface_share reply");

        let list_reply = store.dispatch_surface_op(&state, "surface_list", &Map::new(), None).unwrap();
        assert!(!list_reply.to_string().contains(secret_pass), "pass must never be stored or exposed in surface_list");

        let req_without_pass: Map<String, Value> = serde_json::from_value(json!({
            "host_actor": "ana-mac",
            "peer_actor": "link",
            "signal_url": origin,
        })).unwrap();
        let refused_reply = store.dispatch_surface_op(&state, "surface_share", &req_without_pass, None).unwrap();
        assert_eq!(refused_reply["room_pass_needed"], true, "refused reply: {refused_reply}");
        assert_eq!(refused_reply["reach_scope"], "loopback");
        let listed = store.dispatch_surface_op(&state, "surface_list", &Map::new(), None).unwrap();
        assert_eq!(listed["room_pass_needed"], true);

        stop.store(true, Ordering::Relaxed);
        handle.join().unwrap();
        let bodies = seen_bodies.lock().unwrap();
        assert_eq!(bodies.len(), 2);
        assert_eq!(bodies[0]["pass"], secret_pass);
        assert_eq!(bodies[0]["host_actor"], "ana-mac");
        assert_eq!(bodies[0]["shared_visitors"], true);
        assert!(bodies[1].get("pass").is_none());
        let _ = fs::remove_dir_all(&dir);
    }
}
