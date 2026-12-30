//! BUDAG Universal Visual Source Registry (`xdive.visual-source.v1`) & lazy authorized MJPEG stream.
//!
//! Input-side dual of `output_router.rs` (`OutputSink`): every visual/AV source — own computers
//! (`computers.json`), allowed AI virtual desktops (`desks.rs`), consented shared room surfaces
//! (`surfaces_party.rs`), and open-DATA catalog entries (`visual-sources-catalog.json`) — is
//! represented by one self-describing row with per-use consent (`preview` / `record` / `broadcast`),
//! live telemetry (`reachable`, `alive`, `width`, `height`, `fps`, `lease_ttl_ms`), and per-source
//! revocable stream leases. Loopback alone never authorizes capture or recording.

use crate::state::ServiceState;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::os::fd::AsRawFd;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

pub const SOURCE_SCHEMA: &str = "xdive.visual-source.v1";
const DEFAULT_LEASE_TTL_MS: u64 = 120_000;
const MAX_LEASE_TTL_MS: u64 = 900_000;
const STREAM_EDGE_PX: u32 = 1280;
const FRAME_INTERVAL_MS: u64 = 66; // ~15 fps cap for remote SSH/desktop MJPEG streams

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ConsentDecision {
    pub allowed: bool,
    pub basis: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SourceConsent {
    pub preview: ConsentDecision,
    pub record: ConsentDecision,
    pub broadcast: ConsentDecision,
}

impl SourceConsent {
    pub fn decision(&self, use_kind: &str) -> Option<&ConsentDecision> {
        match use_kind {
            "preview" => Some(&self.preview),
            "record" => Some(&self.record),
            "broadcast" => Some(&self.broadcast),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VisualSource {
    pub schema: String,
    pub source_id: String,
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub surface_id: Option<String>,
    pub owner: Value,
    pub group: String,
    pub capabilities: Vec<Value>,
    pub tags: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub companion_of: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub explanation: Option<String>,
    pub consent: SourceConsent,
    pub telemetry: Value,
    pub ingest: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub dedupe_display_uuid: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
struct OwnComputerEntry {
    #[serde(default)]
    id: Option<String>,
    name: String,
    #[serde(default)]
    ssh: Option<Vec<String>>,
    #[serde(default)]
    screen: Option<bool>,
    #[serde(default)]
    reader: Option<String>,
}

#[derive(Debug, Clone)]
pub struct SourceLease {
    pub token: String,
    pub source_id: String,
    pub use_kind: String,
    pub expires_at: Instant,
    pub revoked: Arc<AtomicBool>,
}

#[derive(Default)]
pub struct VisualSourceRegistry {
    leases: Mutex<BTreeMap<String, SourceLease>>,
    seq: Mutex<u64>,
}

impl VisualSourceRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    fn next_token(&self) -> String {
        let mut seq = self.seq.lock().unwrap_or_else(|e| e.into_inner());
        *seq += 1;
        let now_ns = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let mut raw = [0u8; 24];
        if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
            let _ = f.read_exact(&mut raw);
        }
        let mut out = String::with_capacity(64);
        for b in raw {
            out.push_str(&format!("{b:02x}"));
        }
        out.push_str(&format!("{:08x}{:08x}", (now_ns & 0xffff_ffff) as u32, (*seq & 0xffff_ffff) as u32));
        out
    }

    /// Reads `~/.xdive/capabilities-settings.json` (`ai_desktops_enabled`, absent defaults to `true`).
    pub fn ai_desktops_enabled(data_dir: &Path) -> bool {
        let path = data_dir.join("capabilities-settings.json");
        let Ok(raw) = std::fs::read_to_string(&path) else {
            return true;
        };
        let Ok(doc) = serde_json::from_str::<Value>(&raw) else {
            return true;
        };
        match doc.get("ai_desktops_enabled") {
            Some(Value::Bool(b)) => *b,
            _ => true,
        }
    }

    fn slug(name: &str) -> String {
        let mut out = String::new();
        let mut last_dash = false;
        for ch in name.trim().chars() {
            if ch.is_ascii_alphanumeric() {
                out.push(ch.to_ascii_lowercase());
                last_dash = false;
            } else if !last_dash && !out.is_empty() {
                out.push('-');
                last_dash = true;
            }
        }
        let trimmed = out.trim_matches('-').to_string();
        if trimmed.is_empty() { "source".to_string() } else { trimmed }
    }

    fn read_own_computers(data_dir: &Path) -> Vec<OwnComputerEntry> {
        let path = data_dir.join("computers.json");
        let Ok(raw) = std::fs::read_to_string(path) else {
            return Vec::new();
        };
        serde_json::from_str::<Vec<OwnComputerEntry>>(&raw).unwrap_or_default()
    }

    fn read_catalog(data_dir: &Path) -> Vec<VisualSource> {
        let path = data_dir.join("visual-sources-catalog.json");
        let Ok(raw) = std::fs::read_to_string(path) else {
            return Vec::new();
        };
        let Ok(val) = serde_json::from_str::<Value>(&raw) else {
            return Vec::new();
        };
        let arr = val.get("sources").and_then(Value::as_array).or_else(|| val.as_array());
        arr.into_iter()
            .flatten()
            .filter_map(|row| serde_json::from_value::<VisualSource>(row.clone()).ok())
            .collect()
    }

    fn computer_stable_key(comp: &OwnComputerEntry) -> String {
        if let Some(id) = comp.id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            return Self::slug(id);
        }
        if let Some(ssh) = comp.ssh.as_ref() {
            if let Some(target) = ssh.iter().skip(1).rev().find(|arg| !arg.starts_with('-')) {
                let host = target.rsplit('@').next().unwrap_or(target);
                if !host.trim().is_empty() {
                    return Self::slug(host);
                }
            }
        }
        Self::slug(&comp.name)
    }

    /// Discovers all allowed visual sources from xDive's live state + open DATA files.
    pub fn discover(&self, state: &ServiceState, data_dir: &Path) -> Vec<VisualSource> {
        let mut out = Vec::new();
        let base_url = state.http_url();

        // 1. Own computers with `screen: true` and an SSH transport (`Mac 2`, `Windows` ASUS, etc.)
        for comp in Self::read_own_computers(data_dir) {
            if comp.screen != Some(true) {
                continue;
            }
            let Some(ssh) = comp.ssh.as_ref().filter(|s| !s.is_empty()) else {
                continue;
            };
            let _ = ssh;
            let slug = Self::computer_stable_key(&comp);
            let source_id = format!("own-computer:{slug}:screen");
            let stream_path = format!("/v1/sources/{}/stream.mjpeg", percent_encode(&source_id));
            out.push(VisualSource {
                schema: SOURCE_SCHEMA.to_string(),
                source_id: source_id.clone(),
                label: comp.name.clone(),
                surface_id: None,
                owner: json!({ "kind": "computer", "id": slug, "name": comp.name }),
                group: "other-computers".to_string(),
                capabilities: vec![json!({ "modality": "video" })],
                tags: vec!["screen".to_string(), "remote".to_string(), "own_computer".to_string()],
                companion_of: None,
                explanation: None,
                consent: SourceConsent {
                    preview: ConsentDecision { allowed: true, basis: "own_computer_screen_enabled".to_string() },
                    record: ConsentDecision { allowed: true, basis: "own_computer_screen_enabled".to_string() },
                    broadcast: ConsentDecision { allowed: true, basis: "own_computer_screen_enabled".to_string() },
                },
                telemetry: json!({
                    "lease_ttl_ms": DEFAULT_LEASE_TTL_MS
                }),
                ingest: json!({
                    "obs_kind": "ffmpeg_source",
                    "stream_path": stream_path,
                    "lease_endpoint": format!("{base_url}/v1/sources/lease"),
                    "obs_settings": {
                        "is_local_file": false,
                        "input_format": "mpjpeg",
                        "close_when_inactive": false,
                        "restart_on_activate": false,
                        "reconnect_delay_sec": 2,
                        "buffering_mb": 0
                    },
                    "encoder_profile": "screen"
                }),
                dedupe_display_uuid: None,
            });
        }

        // 2. Allowed AI virtual desktops (strictly gated by capabilities-settings.json `ai_desktops_enabled`)
        if Self::ai_desktops_enabled(data_dir) {
            for desk in state.computer_rpc().list_desks_snapshot() {
                let source_id = format!("ai-desktop:{}", desk.id);
                let label = desk.name.clone().unwrap_or_else(|| {
                    desk.owner.clone().map(|w| format!("{w}’s Desktop")).unwrap_or_else(|| format!("AI Desktop {}", desk.id))
                });
                let stream_path = format!("/v1/sources/{}/stream.mjpeg", percent_encode(&source_id));
                let mut telemetry = Map::new();
                telemetry.insert("reachable".into(), json!(true));
                telemetry.insert("alive".into(), json!(desk.has_hub));
                if let Some((w, h)) = desk.frame_size {
                    if w > 0 && h > 0 {
                        telemetry.insert("width".into(), json!(w));
                        telemetry.insert("height".into(), json!(h));
                    }
                }
                telemetry.insert("lease_ttl_ms".into(), json!(DEFAULT_LEASE_TTL_MS));

                let ingest = if let Some(uuid) = desk.display_uuid.as_deref() {
                    json!({
                        "obs_kind": "screen_capture",
                        "obs_settings": {
                            "type": 0,
                            "display_uuid": uuid,
                            "show_cursor": true,
                            "hide_obs": true
                        },
                        "encoder_profile": "screen"
                    })
                } else {
                    json!({
                        "obs_kind": "ffmpeg_source",
                        "stream_path": stream_path,
                        "lease_endpoint": format!("{base_url}/v1/sources/lease"),
                        "obs_settings": {
                            "is_local_file": false,
                            "input_format": "mpjpeg",
                            "close_when_inactive": false,
                            "restart_on_activate": false,
                            "reconnect_delay_sec": 2,
                            "buffering_mb": 0
                        },
                        "encoder_profile": "screen"
                    })
                };

                out.push(VisualSource {
                    schema: SOURCE_SCHEMA.to_string(),
                    source_id,
                    label,
                    surface_id: Some(format!("desk:{}", desk.id)),
                    owner: json!({
                        "kind": "actor",
                        "id": desk.owner.clone().unwrap_or_else(|| desk.id.clone()),
                        "name": desk.owner.clone().unwrap_or_else(|| "AI".to_string())
                    }),
                    group: "ai-desktops".to_string(),
                    capabilities: vec![json!({ "modality": "video" })],
                    tags: vec!["screen".to_string(), "ai_desktop".to_string()],
                    companion_of: None,
                    explanation: None,
                    consent: SourceConsent {
                        preview: ConsentDecision { allowed: true, basis: "ai_desktops_enabled".to_string() },
                        record: ConsentDecision { allowed: true, basis: "ai_desktops_enabled".to_string() },
                        broadcast: ConsentDecision { allowed: true, basis: "ai_desktops_enabled".to_string() },
                    },
                    telemetry: Value::Object(telemetry),
                    ingest,
                    dedupe_display_uuid: desk.display_uuid,
                });
            }
        }

        // 3. Consented shared room surfaces (visibility alone grants preview only; record/broadcast need explicit consent)
        let query = Map::new();
        if let Ok(shared) = state.surfaces_party().shared_surfaces(&query) {
            if shared.get("active").and_then(Value::as_bool) == Some(true) {
                let room_id = shared.get("room_id").and_then(Value::as_str).unwrap_or("room");
                for row in shared.get("surfaces").and_then(Value::as_array).into_iter().flatten() {
                    let Some(sid) = row.get("surface_id").and_then(Value::as_str).filter(|s| !s.is_empty()) else {
                        continue;
                    };
                    let title = row
                        .get("title")
                        .and_then(Value::as_str)
                        .filter(|s| !s.trim().is_empty())
                        .unwrap_or("Shared Screen")
                        .trim()
                        .to_string();
                    let kind = row.get("kind").and_then(Value::as_str).unwrap_or("screen");
                    let record_ok = row.get("record_allowed").and_then(Value::as_bool) == Some(true);
                    let broadcast_ok = row.get("broadcast_allowed").and_then(Value::as_bool) == Some(true);
                    let source_id = format!("surface:{room_id}:{sid}");
                    let mut telemetry = Map::new();
                    telemetry.insert("reachable".into(), json!(true));
                    telemetry.insert("alive".into(), json!(true));
                    if let Some(w) = row.get("width").and_then(Value::as_f64).filter(|v| v.is_finite() && *v > 0.0) {
                        telemetry.insert("width".into(), json!(w.round() as u64));
                    }
                    if let Some(h) = row.get("height").and_then(Value::as_f64).filter(|v| v.is_finite() && *v > 0.0) {
                        telemetry.insert("height".into(), json!(h.round() as u64));
                    }
                    out.push(VisualSource {
                        schema: SOURCE_SCHEMA.to_string(),
                        source_id,
                        label: title.clone(),
                        surface_id: Some(sid.to_string()),
                        owner: json!({
                            "kind": "friend",
                            "id": row.get("owner_actor").and_then(Value::as_str).unwrap_or(room_id),
                            "name": row.get("owner_name").and_then(Value::as_str).unwrap_or(&title)
                        }),
                        group: "friends".to_string(),
                        capabilities: vec![json!({ "modality": "video" })],
                        tags: vec![kind.to_string(), "friend".to_string(), "remote".to_string()],
                        companion_of: None,
                        explanation: None,
                        consent: SourceConsent {
                            preview: ConsentDecision { allowed: true, basis: "room_surface_visible".to_string() },
                            record: ConsentDecision {
                                allowed: record_ok,
                                basis: if record_ok { "room_record_consent" } else { "recording_consent_required" }.to_string(),
                            },
                            broadcast: ConsentDecision {
                                allowed: broadcast_ok,
                                basis: if broadcast_ok { "room_broadcast_consent" } else { "broadcast_consent_required" }.to_string(),
                            },
                        },
                        telemetry: Value::Object(telemetry),
                        ingest: json!({
                            "obs_kind": "browser_source",
                            "obs_settings": {
                                "is_local_file": false,
                                "width": 1280,
                                "height": 720,
                                "fps_custom": true,
                                "fps": 30
                            },
                            "encoder_profile": "screen"
                        }),
                        dedupe_display_uuid: None,
                    });
                }
            }
        }

        // 4. Open-DATA catalog entries (extensible without Rust changes)
        for entry in Self::read_catalog(data_dir) {
            if !out.iter().any(|existing| existing.source_id == entry.source_id) {
                out.push(entry);
            }
        }

        out
    }

    pub fn list_payload(&self, state: &ServiceState, data_dir: &Path) -> Value {
        json!({
            "ok": true,
            "sources": self.discover(state, data_dir)
        })
    }

    pub fn issue_lease(
        &self,
        state: &ServiceState,
        data_dir: &Path,
        source_id: &str,
        use_kind: &str,
        ttl_ms: Option<u64>,
    ) -> Result<Value, (u16, Value)> {
        if !matches!(use_kind, "preview" | "record" | "broadcast") {
            return Err((400, json!({ "ok": false, "error": "use must be preview, record, or broadcast" })));
        }
        let sources = self.discover(state, data_dir);
        let Some(source) = sources.iter().find(|s| s.source_id == source_id) else {
            return Err((404, json!({ "ok": false, "error": "source_not_found" })));
        };
        let Some(decision) = source.consent.decision(use_kind) else {
            return Err((400, json!({ "ok": false, "error": "invalid_use" })));
        };
        if !decision.allowed {
            return Err((
                403,
                json!({
                    "ok": false,
                    "error": "consent_denied",
                    "basis": decision.basis,
                    "source_id": source_id,
                    "use": use_kind
                }),
            ));
        }

        let ttl = ttl_ms.unwrap_or(DEFAULT_LEASE_TTL_MS).clamp(5_000, MAX_LEASE_TTL_MS);
        let token = self.next_token();
        let lease = SourceLease {
            token: token.clone(),
            source_id: source_id.to_string(),
            use_kind: use_kind.to_string(),
            expires_at: Instant::now() + Duration::from_millis(ttl),
            revoked: Arc::new(AtomicBool::new(false)),
        };

        {
            let mut map = self.leases.lock().unwrap_or_else(|e| e.into_inner());
            let now = Instant::now();
            map.retain(|_, v| !v.revoked.load(Ordering::Relaxed) && v.expires_at > now);
            map.insert(token.clone(), lease);
        }

        let stream_url = format!(
            "{}/v1/sources/{}/stream.mjpeg?lease={}",
            state.http_url(),
            percent_encode(source_id),
            percent_encode(&token)
        );
        Ok(json!({
            "ok": true,
            "lease_token": token,
            "source_id": source_id,
            "use": use_kind,
            "expires_in_ms": ttl,
            "stream_url": stream_url
        }))
    }

    pub fn revoke_lease(&self, token: &str) -> bool {
        let mut map = self.leases.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(lease) = map.remove(token) {
            lease.revoked.store(true, Ordering::SeqCst);
            true
        } else {
            false
        }
    }

    pub fn renew_lease(
        &self,
        state: &ServiceState,
        data_dir: &Path,
        token: &str,
        ttl_ms: Option<u64>,
    ) -> Result<Value, (u16, Value)> {
        let existing = {
            let map = self.leases.lock().unwrap_or_else(|e| e.into_inner());
            map.get(token).cloned()
        };
        let Some(lease) = existing else {
            return Err((403, json!({ "ok": false, "error": "invalid_or_revoked_lease" })));
        };
        if let Err((code, err)) = self.validate_lease(state, data_dir, &lease.source_id, token) {
            return Err((code, json!({ "ok": false, "error": err })));
        }
        let ttl = ttl_ms.unwrap_or(DEFAULT_LEASE_TTL_MS).clamp(5_000, MAX_LEASE_TTL_MS);
        let mut map = self.leases.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = map.get_mut(token) {
            entry.expires_at = Instant::now() + Duration::from_millis(ttl);
            Ok(json!({
                "ok": true,
                "lease_token": token,
                "source_id": entry.source_id,
                "use": entry.use_kind,
                "expires_in_ms": ttl
            }))
        } else {
            Err((403, json!({ "ok": false, "error": "invalid_or_revoked_lease" })))
        }
    }

    pub fn validate_lease(
        &self,
        state: &ServiceState,
        data_dir: &Path,
        source_id: &str,
        token: &str,
    ) -> Result<SourceLease, (u16, &'static str)> {
        if token.trim().is_empty() {
            return Err((401, "missing_source_lease"));
        }
        let lease = {
            let map = self.leases.lock().unwrap_or_else(|e| e.into_inner());
            map.get(token).cloned()
        };
        let Some(lease) = lease else {
            return Err((403, "invalid_or_revoked_lease"));
        };
        if lease.revoked.load(Ordering::SeqCst) {
            return Err((403, "lease_revoked"));
        }
        if Instant::now() >= lease.expires_at {
            let _ = self.revoke_lease(token);
            return Err((403, "lease_expired"));
        }
        if lease.source_id != source_id {
            return Err((403, "lease_source_mismatch"));
        }
        let sources = self.discover(state, data_dir);
        let Some(source) = sources.into_iter().find(|s| s.source_id == source_id) else {
            return Err((403, "source_unavailable_or_revoked"));
        };
        if !source.consent.decision(&lease.use_kind).is_some_and(|d| d.allowed) {
            return Err((403, "consent_revoked"));
        }
        Ok(lease)
    }

    fn find_own_computer(&self, data_dir: &Path, source_id: &str) -> Option<OwnComputerEntry> {
        let slug = source_id.strip_prefix("own-computer:")?.strip_suffix(":screen")?;
        Self::read_own_computers(data_dir)
            .into_iter()
            .find(|c| c.screen == Some(true) && Self::computer_stable_key(c) == slug)
    }
}

struct SharedChildGuard(Arc<Mutex<Option<Child>>>);
impl SharedChildGuard {
    fn kill_now(slot: &Mutex<Option<Child>>) {
        if let Ok(mut g) = slot.lock() {
            if let Some(child) = g.as_mut() {
                let _ = child.kill();
            }
        }
    }
}
impl Drop for SharedChildGuard {
    fn drop(&mut self) {
        if let Ok(mut g) = self.0.lock() {
            if let Some(mut child) = g.take() {
                let _ = child.kill();
                let _ = child.wait();
            }
        }
    }
}

/// Per-syscall non-blocking peek (`MSG_PEEK | MSG_DONTWAIT`) that never mutates `O_NONBLOCK`
/// on the underlying file description shared with the frame writer thread.
fn peer_disconnected(stream: &TcpStream) -> bool {
    let mut probe = [0u8; 1];
    let n = unsafe {
        libc::recv(
            stream.as_raw_fd(),
            probe.as_mut_ptr().cast::<libc::c_void>(),
            1,
            libc::MSG_PEEK | libc::MSG_DONTWAIT,
        )
    };
    if n == 0 {
        return true;
    }
    if n > 0 {
        return false;
    }
    let err = std::io::Error::last_os_error();
    !matches!(
        err.kind(),
        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::Interrupted
    )
}

fn spawn_stream_watchdog(
    stream: &TcpStream,
    state: Arc<ServiceState>,
    shutdown: Arc<AtomicBool>,
    stop_flag: Arc<AtomicBool>,
    child_slot: Arc<Mutex<Option<Child>>>,
    data_dir: PathBuf,
    source_id: String,
    token: String,
) -> std::io::Result<std::thread::JoinHandle<()>> {
    let probe_stream = stream.try_clone()?;
    std::thread::Builder::new()
        .name("xdive-src-watchdog".to_string())
        .spawn(move || {
            while !stop_flag.load(Ordering::Acquire) {
                if shutdown.load(Ordering::Relaxed)
                    || peer_disconnected(&probe_stream)
                    || state
                        .visual_sources()
                        .validate_lease(&state, &data_dir, &source_id, &token)
                        .is_err()
                {
                    stop_flag.store(true, Ordering::Release);
                    SharedChildGuard::kill_now(&child_slot);
                    let _ = probe_stream.shutdown(std::net::Shutdown::Both);
                    break;
                }
                std::thread::sleep(Duration::from_millis(100));
            }
        })
}

const EMBEDDED_LOOK_FROM_HERE_PY: &str =
    include_str!("../../../app/Sources/XdiveClient/Resources/look-from-here.py");

fn find_look_from_here_script() -> Option<String> {
    let mut candidates = vec![
        PathBuf::from("/Applications/xdive.app/Contents/Resources/xdive_XdiveClient.bundle/look-from-here.py"),
    ];
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            candidates.push(dir.join("../Resources/xdive_XdiveClient.bundle/look-from-here.py"));
        }
    }
    for p in candidates {
        if let Ok(s) = std::fs::read_to_string(p) {
            return Some(s);
        }
    }
    Some(EMBEDDED_LOOK_FROM_HERE_PY.to_string())
}

fn shell_single_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\"'\"'"))
}

fn write_mjpeg_frame(stream: &mut TcpStream, jpeg: &[u8]) -> std::io::Result<()> {
    let part_header = format!(
        "--frame\r\nContent-Type: image/jpeg\r\nContent-Length: {}\r\n\r\n",
        jpeg.len()
    );
    stream.write_all(part_header.as_bytes())?;
    stream.write_all(jpeg)?;
    stream.write_all(b"\r\n")?;
    stream.flush()
}

#[allow(clippy::too_many_arguments)]
fn stream_own_computer_with_watchdog<F>(
    stream: &mut TcpStream,
    state: &Arc<ServiceState>,
    shutdown: &Arc<AtomicBool>,
    data_dir: &Path,
    source_id: &str,
    token: &str,
    comp: &OwnComputerEntry,
    spawn_wd: F,
) where
    F: FnOnce(
        &TcpStream,
        Arc<ServiceState>,
        Arc<AtomicBool>,
        Arc<AtomicBool>,
        Arc<Mutex<Option<Child>>>,
        PathBuf,
        String,
        String,
    ) -> std::io::Result<std::thread::JoinHandle<()>>,
{
    let Some(ssh) = comp.ssh.as_ref().filter(|s| !s.is_empty()) else {
        return;
    };
    let mut cmd = Command::new(&ssh[0]);
    cmd.args(&ssh[1..]);
    if let Some(reader) = comp.reader.as_deref() {
        cmd.arg(reader);
    } else {
        let Some(script) = find_look_from_here_script() else {
            return;
        };
        let entry = json!({ "screen": true }).to_string();
        let remote_cmd = ["python3", "-I", "-u", "-c", &script, &entry]
            .into_iter()
            .map(shell_single_quote)
            .collect::<Vec<_>>()
            .join(" ");
        cmd.arg(remote_cmd);
    }
    cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null());
    let Ok(mut child) = cmd.spawn() else {
        return;
    };
    let (Some(mut child_in), Some(child_out)) = (child.stdin.take(), child.stdout.take()) else {
        let _ = child.kill();
        let _ = child.wait();
        return;
    };
    let child_slot = Arc::new(Mutex::new(Some(child)));
    let _guard = SharedChildGuard(Arc::clone(&child_slot));
    let stop_flag = Arc::new(AtomicBool::new(false));

    // Fail closed if watchdog setup (socket clone or thread spawn) fails: never enter blocking reads unguarded.
    let Ok(watchdog) = spawn_wd(
        stream,
        Arc::clone(state),
        Arc::clone(shutdown),
        Arc::clone(&stop_flag),
        Arc::clone(&child_slot),
        data_dir.to_path_buf(),
        source_id.to_string(),
        token.to_string(),
    ) else {
        stop_flag.store(true, Ordering::Release);
        SharedChildGuard::kill_now(&child_slot);
        drop(_guard);
        return;
    };

    let registry = state.visual_sources();
    let mut reader = BufReader::new(child_out);
    let ask_line = format!("{{\"edge\":{STREAM_EDGE_PX}}}\n");

    while !shutdown.load(Ordering::Relaxed) && !stop_flag.load(Ordering::Acquire) {
        if registry.validate_lease(state, data_dir, source_id, token).is_err() || peer_disconnected(stream) {
            break;
        }
        let tick_start = Instant::now();
        if child_in.write_all(ask_line.as_bytes()).is_err() || child_in.flush().is_err() {
            break;
        }
        let mut line = String::new();
        match reader.read_line(&mut line) {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }
        if stop_flag.load(Ordering::Acquire) {
            break;
        }
        let Ok(meta) = serde_json::from_str::<Value>(&line) else {
            break;
        };
        let pic_len = meta.get("picture").and_then(Value::as_u64).unwrap_or(0) as usize;
        if pic_len > 20 * 1024 * 1024 {
            break;
        }
        if pic_len > 0 {
            let mut buf = vec![0u8; pic_len];
            if reader.read_exact(&mut buf).is_err() {
                break;
            }
            if stop_flag.load(Ordering::Acquire)
                || registry.validate_lease(state, data_dir, source_id, token).is_err()
            {
                break;
            }
            if write_mjpeg_frame(stream, &buf).is_err() {
                break;
            }
        }
        let elapsed = tick_start.elapsed();
        if elapsed < Duration::from_millis(FRAME_INTERVAL_MS) {
            std::thread::sleep(Duration::from_millis(FRAME_INTERVAL_MS) - elapsed);
        }
    }

    stop_flag.store(true, Ordering::Release);
    SharedChildGuard::kill_now(&child_slot);
    drop(_guard);
    let _ = watchdog.join();
}

pub fn handle_stream_mjpeg(
    mut stream: TcpStream,
    state: Arc<ServiceState>,
    shutdown: Arc<AtomicBool>,
    source_id: String,
    token: String,
) {
    let data_dir = state.data_dir_resolved();
    let registry = state.visual_sources();
    if let Err((code, err)) = registry.validate_lease(&state, &data_dir, &source_id, &token) {
        let body = json!({ "ok": false, "error": err }).to_string();
        let reason = if code == 401 { "Unauthorized" } else { "Forbidden" };
        let header = format!(
            "HTTP/1.1 {code} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        );
        let _ = stream.write_all(header.as_bytes());
        let _ = stream.write_all(body.as_bytes());
        let _ = stream.flush();
        return;
    }

    let _ = stream.set_write_timeout(Some(Duration::from_millis(1000)));
    let _ = stream.set_nodelay(true);
    let head = "HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=frame\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n";
    if stream.write_all(head.as_bytes()).is_err() || stream.flush().is_err() {
        return;
    }

    // Stream branch 1: Own Computer via lazy SSH look-from-here protocol
    if let Some(comp) = registry.find_own_computer(&data_dir, &source_id) {
        stream_own_computer_with_watchdog(
            &mut stream,
            &state,
            &shutdown,
            &data_dir,
            &source_id,
            &token,
            &comp,
            spawn_stream_watchdog,
        );
        return;
    }

    // Stream branch 2: AI Virtual Desktop via ComputerRpcHub latest JPEG (with active keep-alive
    // and immediate idle disconnect/revocation detection)
    if let Some(desk_id) = source_id.strip_prefix("ai-desktop:") {
        let mut last_seq: u32 = 0;
        let mut last_keepalive = Instant::now() - Duration::from_secs(60);
        while !shutdown.load(Ordering::Relaxed) {
            if peer_disconnected(&stream)
                || registry.validate_lease(&state, &data_dir, &source_id, &token).is_err()
            {
                break;
            }
            if last_keepalive.elapsed() >= Duration::from_secs(15) {
                if !state.computer_rpc().keep_desk_awake(desk_id) {
                    break;
                }
                last_keepalive = Instant::now();
            }
            if let Some((seq, jpeg)) = state.computer_rpc().desk_latest_jpeg(desk_id) {
                if seq != last_seq && !jpeg.is_empty() {
                    last_seq = seq;
                    if write_mjpeg_frame(&mut stream, &jpeg).is_err() {
                        break;
                    }
                }
            }
            std::thread::sleep(Duration::from_millis(FRAME_INTERVAL_MS));
        }
    }
}

pub fn percent_encode(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for b in input.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::ServiceConfig;
    use std::sync::atomic::AtomicU64;

    static TEST_SEQ: AtomicU64 = AtomicU64::new(1);

    fn temp_test_dir(tag: &str) -> PathBuf {
        let seq = TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("xdive-vs-{tag}-{}-{seq}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn make_state(dir: &Path) -> Arc<ServiceState> {
        let mut cfg = ServiceConfig::default();
        cfg.auto_approve_rules_path = dir.join("rules.json");
        cfg.owner_token = Some("secret-app-token".to_string());
        Arc::new(ServiceState::new(cfg))
    }

    #[test]
    fn discovers_own_computers_ai_desktops_and_catalog_with_output_sink_parity() {
        let tmp = temp_test_dir("discover");
        std::fs::write(
            tmp.join("computers.json"),
            serde_json::to_string(&json!([
                { "name": "This Mac" },
                { "name": "Mac 2", "ssh": ["/usr/bin/ssh", "mac2.local"], "screen": true },
                { "name": "Windows", "ssh": ["/usr/bin/ssh", "windows-pc"], "screen": true, "reader": "look.ps1" },
                { "name": "Rented 1", "ssh": ["/usr/bin/ssh", "rented-1"] }
            ])).unwrap(),
        )
        .unwrap();
        std::fs::write(
            tmp.join("visual-sources-catalog.json"),
            serde_json::to_string(&json!({
                "sources": [{
                    "schema": SOURCE_SCHEMA,
                    "source_id": "catalog:studio-b:cam",
                    "label": "Studio B Camera",
                    "owner": { "kind": "catalog", "id": "studio-b", "name": "Studio B" },
                    "group": "cameras",
                    "capabilities": [{ "modality": "video" }],
                    "tags": ["camera", "remote"],
                    "consent": {
                        "preview": { "allowed": true, "basis": "catalog_opt_in" },
                        "record": { "allowed": true, "basis": "catalog_opt_in" },
                        "broadcast": { "allowed": false, "basis": "broadcast_consent_required" }
                    },
                    "telemetry": { "reachable": true },
                    "ingest": { "obs_kind": "ffmpeg_source", "obs_settings": { "input": "rtsp://127.0.0.1/studio-b" }, "encoder_profile": "camera" }
                }]
            })).unwrap(),
        )
        .unwrap();

        let state = make_state(&tmp);
        state.computer_rpc().know_desks(&json!({
            "desktops": [{ "id": "d-nova", "name": "Nova’s Desktop", "of": ["nova"], "theirs": false }]
        }));

        let payload = state.visual_sources().list_payload(&state, &tmp);
        assert_eq!(payload["ok"], true);
        let sources = payload["sources"].as_array().unwrap();
        let ids: Vec<&str> = sources.iter().filter_map(|s| s["source_id"].as_str()).collect();
        assert_eq!(
            ids,
            vec![
                "own-computer:mac2-local:screen",
                "own-computer:windows-pc:screen",
                "ai-desktop:d-nova",
                "catalog:studio-b:cam"
            ]
        );
        // OutputSink parity checks: unknown reachability and measurements stay omitted
        let mac2 = &sources[0];
        assert_eq!(mac2["label"], "Mac 2");
        assert_eq!(mac2["capabilities"][0]["modality"], "video");
        assert!(mac2["telemetry"].get("reachable").is_none(), "omit unknown reachability for configured SSH computer");
        assert!(mac2["telemetry"].get("width").is_none(), "leave unknown measurements unset");
        assert_eq!(mac2["consent"]["record"]["allowed"], true);

        // Disabling ai_desktops_enabled immediately hides AI desktops and revokes active leases
        let lease = state
            .visual_sources()
            .issue_lease(&state, &tmp, "ai-desktop:d-nova", "record", Some(60_000))
            .unwrap();
        let tok = lease["lease_token"].as_str().unwrap().to_string();
        assert!(state.visual_sources().validate_lease(&state, &tmp, "ai-desktop:d-nova", &tok).is_ok());
        assert!(state.visual_sources().renew_lease(&state, &tmp, &tok, Some(120_000)).is_ok());

        std::fs::write(tmp.join("capabilities-settings.json"), r#"{"ai_desktops_enabled":false}"#).unwrap();
        let after = state.visual_sources().list_payload(&state, &tmp);
        assert!(!after["sources"].as_array().unwrap().iter().any(|s| s["source_id"] == "ai-desktop:d-nova"));
        assert_eq!(
            state.visual_sources().validate_lease(&state, &tmp, "ai-desktop:d-nova", &tok).unwrap_err().0,
            403
        );
        assert_eq!(
            state.visual_sources().renew_lease(&state, &tmp, &tok, Some(120_000)).unwrap_err().0,
            403
        );
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn enforces_per_use_consent_source_scoping_and_revocation() {
        let tmp = temp_test_dir("consent");
        std::fs::write(
            tmp.join("computers.json"),
            serde_json::to_string(&json!([
                { "name": "Mac 2", "ssh": ["/usr/bin/ssh", "mac2.local"], "screen": true },
                { "name": "Windows", "ssh": ["/usr/bin/ssh", "windows-pc"], "screen": true }
            ])).unwrap(),
        )
        .unwrap();
        std::fs::write(
            tmp.join("visual-sources-catalog.json"),
            serde_json::to_string(&json!({
                "sources": [{
                    "schema": SOURCE_SCHEMA,
                    "source_id": "surface:room1:friend-screen",
                    "surface_id": "friend-screen",
                    "label": "Alex’s Screen",
                    "owner": { "kind": "friend", "id": "alex", "name": "Alex" },
                    "group": "friends",
                    "capabilities": [{ "modality": "video" }],
                    "tags": ["screen", "friend"],
                    "consent": {
                        "preview": { "allowed": true, "basis": "room_surface_visible" },
                        "record": { "allowed": false, "basis": "recording_consent_required" },
                        "broadcast": { "allowed": false, "basis": "broadcast_consent_required" }
                    },
                    "telemetry": { "reachable": true, "alive": true },
                    "ingest": { "obs_kind": "browser_source", "obs_settings": {}, "encoder_profile": "screen" }
                }]
            })).unwrap(),
        )
        .unwrap();

        let state = make_state(&tmp);
        let reg = state.visual_sources();

        // Room visibility grants preview, refuses record and broadcast
        assert!(reg.issue_lease(&state, &tmp, "surface:room1:friend-screen", "preview", None).is_ok());
        let rec_err = reg.issue_lease(&state, &tmp, "surface:room1:friend-screen", "record", None).unwrap_err();
        assert_eq!(rec_err.0, 403);
        assert_eq!(rec_err.1["basis"], "recording_consent_required");

        // Lease for Mac 2 cannot read Windows
        let mac2_lease = reg.issue_lease(&state, &tmp, "own-computer:mac2-local:screen", "record", None).unwrap();
        let tok = mac2_lease["lease_token"].as_str().unwrap();
        assert!(reg.validate_lease(&state, &tmp, "own-computer:mac2-local:screen", tok).is_ok());
        assert_eq!(
            reg.validate_lease(&state, &tmp, "own-computer:windows-pc:screen", tok).unwrap_err(),
            (403, "lease_source_mismatch")
        );

        // Revocation stops access immediately
        assert!(reg.revoke_lease(tok));
        assert_eq!(
            reg.validate_lease(&state, &tmp, "own-computer:mac2-local:screen", tok).unwrap_err().0,
            403
        );
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn stalled_or_partial_jpeg_reader_and_idle_ai_desktop_stop_within_2s_on_disconnect_or_revocation() {
        use std::net::TcpListener;

        let tmp = temp_test_dir("watchdog");
        let pid_file = tmp.join("child.pid");
        // Helper script writes its PID, sends a partial JPEG header + 4 bytes (never finishes), then sleeps 30s
        let stall_cmd = format!(
            "import os, sys, time; open({:?}, 'w').write(str(os.getpid())); sys.stdin.readline(); sys.stdout.write('{{\"picture\":4096}}\\n'); sys.stdout.flush(); sys.stdout.buffer.write(b'\\xff\\xd8\\xff\\xe0'); sys.stdout.buffer.flush(); time.sleep(30)",
            pid_file.to_string_lossy()
        );
        std::fs::write(
            tmp.join("computers.json"),
            serde_json::to_string(&json!([
                {
                    "id": "stalled-box",
                    "name": "Stalled Box",
                    "ssh": ["/usr/bin/python3", "-I", "-u", "-c"],
                    "screen": true,
                    "reader": stall_cmd
                }
            ]))
            .unwrap(),
        )
        .unwrap();

        let state = make_state(&tmp);
        state.computer_rpc().know_desks(&json!({
            "desktops": [{ "id": "d-idle", "name": "Idle Desk", "of": ["nova"], "theirs": false }]
        }));

        // Case 1: Partial JPEG stall reaped within < 2s on lease revocation
        let lease1 = state
            .visual_sources()
            .issue_lease(&state, &tmp, "own-computer:stalled-box:screen", "record", Some(60_000))
            .unwrap();
        let tok1 = lease1["lease_token"].as_str().unwrap().to_string();

        let listener1 = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let addr1 = listener1.local_addr().unwrap();
        let client1 = TcpStream::connect(addr1).unwrap();
        let (server1, _) = listener1.accept().unwrap();

        let sd1 = Arc::new(AtomicBool::new(false));
        let st1 = Arc::clone(&state);
        let tok1_clone = tok1.clone();
        let t1 = std::thread::spawn(move || {
            handle_stream_mjpeg(server1, st1, sd1, "own-computer:stalled-box:screen".to_string(), tok1_clone);
        });

        // Wait until child is alive and stalled in partial JPEG
        let wait_start = Instant::now();
        while !pid_file.exists() && wait_start.elapsed() < Duration::from_secs(3) {
            std::thread::sleep(Duration::from_millis(25));
        }
        assert!(pid_file.exists(), "stalled child started");
        let child_pid: i32 = std::fs::read_to_string(&pid_file).unwrap().trim().parse().unwrap();
        std::thread::sleep(Duration::from_millis(120));

        let revoke_t0 = Instant::now();
        assert!(state.visual_sources().revoke_lease(&tok1));
        t1.join().unwrap();
        assert!(revoke_t0.elapsed() < Duration::from_secs(2), "revocation reaped stalled partial-JPEG child in {:?}", revoke_t0.elapsed());
        // Verify child process is actually gone
        let alive = unsafe { libc::kill(child_pid, 0) } == 0;
        assert!(!alive, "stalled child PID {child_pid} must be reaped");
        drop(client1);

        // Case 2: Stalled child reaped within < 2s on TCP client disconnect
        let _ = std::fs::remove_file(&pid_file);
        let lease2 = state
            .visual_sources()
            .issue_lease(&state, &tmp, "own-computer:stalled-box:screen", "record", Some(60_000))
            .unwrap();
        let tok2 = lease2["lease_token"].as_str().unwrap().to_string();

        let listener2 = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let addr2 = listener2.local_addr().unwrap();
        let client2 = TcpStream::connect(addr2).unwrap();
        let (server2, _) = listener2.accept().unwrap();

        let sd2 = Arc::new(AtomicBool::new(false));
        let st2 = Arc::clone(&state);
        let t2 = std::thread::spawn(move || {
            handle_stream_mjpeg(server2, st2, sd2, "own-computer:stalled-box:screen".to_string(), tok2);
        });
        let wait_start2 = Instant::now();
        while !pid_file.exists() && wait_start2.elapsed() < Duration::from_secs(3) {
            std::thread::sleep(Duration::from_millis(25));
        }
        assert!(pid_file.exists(), "stalled child 2 started");
        let child_pid2: i32 = std::fs::read_to_string(&pid_file).unwrap().trim().parse().unwrap();
        std::thread::sleep(Duration::from_millis(120));

        let disc_t0 = Instant::now();
        drop(client2);
        t2.join().unwrap();
        assert!(disc_t0.elapsed() < Duration::from_secs(2), "disconnect reaped stalled child in {:?}", disc_t0.elapsed());
        let alive2 = unsafe { libc::kill(child_pid2, 0) } == 0;
        assert!(!alive2, "stalled child 2 PID {child_pid2} must be reaped");

        // Case 3: Idle AI desktop (zero frames ever written) exits loop within < 2s on disconnect so keep-alives stop
        let lease3 = state
            .visual_sources()
            .issue_lease(&state, &tmp, "ai-desktop:d-idle", "record", Some(60_000))
            .unwrap();
        let tok3 = lease3["lease_token"].as_str().unwrap().to_string();

        let listener3 = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let addr3 = listener3.local_addr().unwrap();
        let client3 = TcpStream::connect(addr3).unwrap();
        let (server3, _) = listener3.accept().unwrap();

        let sd3 = Arc::new(AtomicBool::new(false));
        let st3 = Arc::clone(&state);
        let t3 = std::thread::spawn(move || {
            handle_stream_mjpeg(server3, st3, sd3, "ai-desktop:d-idle".to_string(), tok3);
        });
        std::thread::sleep(Duration::from_millis(150));

        let desk_t0 = Instant::now();
        drop(client3);
        t3.join().unwrap();
        assert!(desk_t0.elapsed() < Duration::from_secs(2), "idle AI desktop stream exited in {:?}", desk_t0.elapsed());

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn watchdog_setup_failure_fails_closed_and_slow_consumer_pause_resume_disconnect_survives_peek() {
        use std::net::TcpListener;

        let tmp = temp_test_dir("wd-backpressure");
        let pid_file = tmp.join("before-meta.pid");
        // Reader that stalls BEFORE emitting any metadata line
        let stall_before_meta = format!(
            "import os, time; open({:?}, 'w').write(str(os.getpid())); time.sleep(30)",
            pid_file.to_string_lossy()
        );
        // Steady reader emitting 64 KiB JPEGs so a paused consumer exerts backpressure while watchdog peeks
        let steady_cmd = "import sys; jpg = b'\\xff\\xd8' + (b'\\x00' * 65532) + b'\\xff\\xd9'\nfor _ in sys.stdin:\n sys.stdout.write(f'{{\"picture\":{len(jpg)}}}\\n'); sys.stdout.flush()\n sys.stdout.buffer.write(jpg); sys.stdout.buffer.flush()\n";

        std::fs::write(
            tmp.join("computers.json"),
            serde_json::to_string(&json!([
                {
                    "id": "stall-meta",
                    "name": "Stall Before Meta",
                    "ssh": ["/usr/bin/python3", "-I", "-u", "-c"],
                    "screen": true,
                    "reader": stall_before_meta
                },
                {
                    "id": "steady-box",
                    "name": "Steady Box",
                    "ssh": ["/usr/bin/python3", "-I", "-u", "-c"],
                    "screen": true,
                    "reader": steady_cmd
                }
            ]))
            .unwrap(),
        )
        .unwrap();

        let state = make_state(&tmp);

        // 1. Watchdog setup failure MUST return early and kill/reap the reader instead of blocking on read_line
        let lease_fail = state
            .visual_sources()
            .issue_lease(&state, &tmp, "own-computer:stall-meta:screen", "record", Some(60_000))
            .unwrap();
        let tok_fail = lease_fail["lease_token"].as_str().unwrap().to_string();
        let comp_fail = state.visual_sources().find_own_computer(&tmp, "own-computer:stall-meta:screen").unwrap();

        let listener_f = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let addr_f = listener_f.local_addr().unwrap();
        let _client_f = TcpStream::connect(addr_f).unwrap();
        let (mut server_f, _) = listener_f.accept().unwrap();
        let sd_f = Arc::new(AtomicBool::new(false));

        let t0 = Instant::now();
        stream_own_computer_with_watchdog(
            &mut server_f,
            &state,
            &sd_f,
            &tmp,
            "own-computer:stall-meta:screen",
            &tok_fail,
            &comp_fail,
            |_, _, _, _, _, _, _, _| Err(std::io::Error::new(std::io::ErrorKind::Other, "injected_watchdog_failure")),
        );
        assert!(t0.elapsed() < Duration::from_secs(2), "watchdog setup failure returned early in {:?}", t0.elapsed());
        if let Ok(raw) = std::fs::read_to_string(&pid_file) {
            if let Ok(pid) = raw.trim().parse::<i32>() {
                assert_ne!(unsafe { libc::kill(pid, 0) }, 0, "stalled reader PID {pid} must be reaped on watchdog setup failure");
            }
        }

        // 2. Slow consumer pause -> resume -> disconnect: MSG_PEEK|MSG_DONTWAIT never breaks writer with WouldBlock
        let lease_slow = state
            .visual_sources()
            .issue_lease(&state, &tmp, "own-computer:steady-box:screen", "record", Some(60_000))
            .unwrap();
        let tok_slow = lease_slow["lease_token"].as_str().unwrap().to_string();

        let listener_s = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let addr_s = listener_s.local_addr().unwrap();
        let mut client_s = TcpStream::connect(addr_s).unwrap();
        client_s.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        let (server_s, _) = listener_s.accept().unwrap();

        let sd_s = Arc::new(AtomicBool::new(false));
        let st_s = Arc::clone(&state);
        let t_slow = std::thread::spawn(move || {
            handle_stream_mjpeg(server_s, st_s, sd_s, "own-computer:steady-box:screen".to_string(), tok_slow);
        });

        // Read first frame bytes
        let mut chunk = [0u8; 4096];
        let n1 = client_s.read(&mut chunk).unwrap();
        assert!(n1 > 0, "received initial stream header/frame");

        // Pause reading for 450ms while watchdog runs >=4 MSG_PEEK|MSG_DONTWAIT checks and writer pushes frames
        std::thread::sleep(Duration::from_millis(450));

        // Resume reading and verify stream is STILL alive and delivering fresh frames (no spurious WouldBlock death)
        let mut resumed_bytes = 0usize;
        for _ in 0..40 {
            let n = client_s.read(&mut chunk).unwrap();
            assert!(n > 0, "stream stayed alive after slow consumer pause");
            resumed_bytes += n;
            if resumed_bytes >= 128 * 1024 {
                break;
            }
        }
        assert!(resumed_bytes >= 128 * 1024, "resumed consumer received >= 2 frames ({resumed_bytes} bytes)");

        // Now disconnect and verify clean exit within < 2s
        let disc_t0 = Instant::now();
        drop(client_s);
        t_slow.join().unwrap();
        assert!(disc_t0.elapsed() < Duration::from_secs(2), "slow consumer disconnect reaped in {:?}", disc_t0.elapsed());

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
