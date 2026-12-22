//! Read-only opt-in `ContextProfile` pointer resolver.
//!
//! Anti-god-package law: `xdive` defaults to `mode: "none"` (0 bytes injected).
//! When a user opts in to `"pointer"`, `"room_shared"`, or `"layered"`, this module
//! resolves read-only `file://`, `slot://`, `mcp://`, and `https://` references
//! capped strictly at `max_bytes` — never mutating any user file or owning a DB.

use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};

pub const DEFAULT_CONTEXT_MAX_BYTES: usize = 32_768;

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct ContextPointer {
    #[serde(default)]
    pub kind: String,
    #[serde(default)]
    pub uri: String,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default = "default_true")]
    pub read_only: bool,
    #[serde(default = "default_true")]
    pub optional: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ContextProfile {
    #[serde(default = "default_mode_none")]
    pub mode: String,
    #[serde(default)]
    pub inherit_room_context: bool,
    #[serde(default = "default_max_bytes")]
    pub max_bytes: usize,
    #[serde(default)]
    pub refresh_policy: Option<String>,
    #[serde(default)]
    pub pointers: Vec<ContextPointer>,
}

fn default_mode_none() -> String {
    "none".to_string()
}

fn default_max_bytes() -> usize {
    DEFAULT_CONTEXT_MAX_BYTES
}

impl Default for ContextProfile {
    fn default() -> Self {
        Self {
            mode: "none".to_string(),
            inherit_room_context: false,
            max_bytes: DEFAULT_CONTEXT_MAX_BYTES,
            refresh_policy: None,
            pointers: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ResolvedContext {
    pub mode: String,
    pub bytes: usize,
    pub truncated: bool,
    pub sources: Vec<String>,
    pub text: String,
}

fn truncate_utf8(s: &str, max_bytes: usize) -> (String, bool) {
    if s.len() <= max_bytes {
        return (s.to_string(), false);
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    (s[..end].to_string(), true)
}

fn expand_path_vars(raw: &str, home: &Path, workspace: Option<&Path>) -> PathBuf {
    let mut s = raw.trim().to_string();
    if let Some(rest) = s.strip_prefix("file://") {
        s = rest.to_string();
    }
    if s.starts_with("~/") {
        s = format!("{}/{}", home.to_string_lossy(), &s[2..]);
    }
    s = s.replace("{home}", &home.to_string_lossy());
    if let Some(ws) = workspace {
        s = s.replace("{workspace}", &ws.to_string_lossy());
    }
    PathBuf::from(s)
}

fn resolve_single_pointer(
    ptr: &ContextPointer,
    home: &Path,
    workspace: Option<&Path>,
    harness_slots: &[String],
) -> Result<Option<(String, String)>, String> {
    let uri = ptr.uri.trim();
    if uri.is_empty() {
        return Ok(None);
    }
    let kind = ptr.kind.trim().to_ascii_lowercase();
    let label = ptr
        .label
        .as_deref()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .unwrap_or(uri);

    if kind == "file" || uri.starts_with("file://") || uri.starts_with("~/") || uri.starts_with('/') {
        let path = expand_path_vars(uri, home, workspace);
        match fs::read_to_string(&path) {
            Ok(body) => {
                let header = format!("[Context: {label} ({})]", path.display());
                Ok(Some((path.to_string_lossy().into_owned(), format!("{header}\n{body}"))))
            }
            Err(e) if ptr.optional => {
                let _ = e;
                Ok(None)
            }
            Err(e) => Err(format!("failed to read context pointer {}: {e}", path.display())),
        }
    } else if kind == "harness_slot" || uri.starts_with("slot://") {
        let mut chunks = Vec::new();
        for slot in harness_slots {
            let p = expand_path_vars(slot, home, workspace);
            if p.is_file() {
                if let Ok(body) = fs::read_to_string(&p) {
                    chunks.push(format!("[Slot: {}]\n{body}", p.display()));
                }
            }
        }
        if chunks.is_empty() {
            Ok(None)
        } else {
            Ok(Some((uri.to_string(), chunks.join("\n\n"))))
        }
    } else if kind == "mcp_resource"
        || uri.starts_with("mcp://")
        || kind == "url"
        || uri.starts_with("https://")
        || uri.starts_with("http://")
    {
        // Thin router rule: pass read-only pointer reference line so the peer/harness can inspect it
        Ok(Some((
            uri.to_string(),
            format!("[Context Pointer ({label})]: {uri}"),
        )))
    } else {
        Ok(Some((
            uri.to_string(),
            format!("[Context Pointer ({label})]: {uri}"),
        )))
    }
}

/// Resolve an optional peer/room `ContextProfile` into read-only context text.
/// Returns `Ok(None)` (0 bytes injected) whenever effective mode is `"none"` or empty.
pub fn resolve_context_profile(
    peer_profile: Option<&ContextProfile>,
    room_profile: Option<&ContextProfile>,
    home: &Path,
    workspace: Option<&Path>,
    harness_slots: &[String],
) -> Result<Option<ResolvedContext>, String> {
    let default_profile = ContextProfile::default();
    let peer = peer_profile.unwrap_or(&default_profile);
    let mode = peer.mode.trim().to_ascii_lowercase();

    if mode.is_empty() || mode == "none" {
        return Ok(None);
    }

    let max_bytes = if peer.max_bytes == 0 {
        DEFAULT_CONTEXT_MAX_BYTES
    } else {
        peer.max_bytes
    };

    let mut ordered_pointers: Vec<&ContextPointer> = Vec::new();
    match mode.as_str() {
        "room_shared" => {
            if let Some(rp) = room_profile {
                if !rp.mode.eq_ignore_ascii_case("none") {
                    ordered_pointers.extend(rp.pointers.iter());
                }
            }
        }
        "layered" => {
            if let Some(rp) = room_profile {
                if !rp.mode.eq_ignore_ascii_case("none") {
                    ordered_pointers.extend(rp.pointers.iter());
                }
            }
            ordered_pointers.extend(peer.pointers.iter());
        }
        _ => {
            // "pointer" or any open-DATA pointer mode
            if peer.inherit_room_context {
                if let Some(rp) = room_profile {
                    if !rp.mode.eq_ignore_ascii_case("none") {
                        ordered_pointers.extend(rp.pointers.iter());
                    }
                }
            }
            ordered_pointers.extend(peer.pointers.iter());
        }
    }

    let mut sources = Vec::new();
    let mut parts = Vec::new();
    for ptr in ordered_pointers {
        if let Some((src, chunk)) = resolve_single_pointer(ptr, home, workspace, harness_slots)? {
            sources.push(src);
            parts.push(chunk);
        }
    }

    if parts.is_empty() {
        return Ok(None);
    }

    let combined = parts.join("\n\n");
    let (text, truncated) = truncate_utf8(&combined, max_bytes);
    let bytes = text.len();
    Ok(Some(ResolvedContext {
        mode,
        bytes,
        truncated,
        sources,
        text,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn none_mode_injects_zero_bytes() {
        let dir = std::env::temp_dir();
        let res = resolve_context_profile(None, None, &dir, None, &[]).unwrap();
        assert!(res.is_none());

        let explicit_none = ContextProfile {
            mode: "none".into(),
            pointers: vec![ContextPointer {
                kind: "file".into(),
                uri: "file:///etc/hosts".into(),
                ..Default::default()
            }],
            ..Default::default()
        };
        let res2 = resolve_context_profile(Some(&explicit_none), None, &dir, None, &[]).unwrap();
        assert!(res2.is_none());
    }

    #[test]
    fn layered_mode_combines_room_and_peer_and_enforces_max_bytes() {
        let nonce = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("xdive-ctx-ptr-{nonce}"));
        fs::create_dir_all(&dir).unwrap();
        let room_file = dir.join("room.md");
        let peer_file = dir.join("peer.md");
        fs::write(&room_file, "ROOM_BRIEF_ALPHA").unwrap();
        fs::write(&peer_file, "PEER_RULES_BETA_0123456789").unwrap();

        let room = ContextProfile {
            mode: "pointer".into(),
            pointers: vec![ContextPointer {
                kind: "file".into(),
                uri: format!("file://{}", room_file.display()),
                label: Some("Room Brief".into()),
                ..Default::default()
            }],
            ..Default::default()
        };
        let peer = ContextProfile {
            mode: "layered".into(),
            max_bytes: 60,
            pointers: vec![ContextPointer {
                kind: "file".into(),
                uri: format!("file://{}", peer_file.display()),
                label: Some("Peer Rules".into()),
                ..Default::default()
            }],
            ..Default::default()
        };

        let resolved = resolve_context_profile(Some(&peer), Some(&room), &dir, None, &[])
            .unwrap()
            .unwrap();
        assert_eq!(resolved.mode, "layered");
        assert!(resolved.bytes <= 60);
        assert!(resolved.truncated);
        assert_eq!(resolved.sources.len(), 2);
        assert!(resolved.text.contains("Room Brief"));

        let _ = fs::remove_dir_all(&dir);
    }
}
