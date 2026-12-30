//! Native Level 1, Level 2, and Level 3 Screen Page Server for `xdive-service`.
//!
//! Serves:
//! - `GET /pages/tool:{tool_name}/{rel_path}` (Level 1 built browser modules & Level 2 A2UI v0.9 JSON)
//! - `GET /pages/level3/{tool_name}/{rel_path}` (Level 3 reviewed custom HTML with per-load SHA-256
//!   verification against `approved-screen-files.json` and strict `sandbox allow-scripts` CSP)

use crate::state::{sha256_hex, ServiceState};
use serde_json::{json, Value};
use std::fs;
use std::path::{Path, PathBuf};

const CARD_NAME: &str = "what-this-tool-does-and-how-to-run-it.json";
const MAX_PAGE_BYTES: u64 = 32 * 1024 * 1024;
const LEVEL1_CSP: &str = "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; base-uri 'none'; object-src 'none'; img-src 'self' data:; frame-ancestors 'self'; form-action 'self'";

pub struct RawHttpResponse {
    pub status: u16,
    pub content_type: String,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

impl RawHttpResponse {
    pub fn plain_404(msg: &str, headers: Vec<(String, String)>) -> Self {
        Self {
            status: 404,
            content_type: "text/plain; charset=utf-8".to_string(),
            headers,
            body: msg.as_bytes().to_vec(),
        }
    }

    pub fn json_error(status: u16, payload: Value) -> Self {
        let body = serde_json::to_vec(&payload)
            .unwrap_or_else(|_| br#"{"ok":false,"error":"serialization_failed"}"#.to_vec());
        Self {
            status,
            content_type: "application/json; charset=utf-8".to_string(),
            headers: vec![
                ("Cache-Control".to_string(), "no-store".to_string()),
                ("X-Content-Type-Options".to_string(), "nosniff".to_string()),
            ],
            body,
        }
    }
}

fn page_security_headers() -> Vec<(String, String)> {
    vec![
        ("Cache-Control".to_string(), "no-store".to_string()),
        ("Content-Security-Policy".to_string(), LEVEL1_CSP.to_string()),
        ("Referrer-Policy".to_string(), "no-referrer".to_string()),
        ("X-Content-Type-Options".to_string(), "nosniff".to_string()),
    ]
}

fn is_valid_tool_name(name: &str) -> bool {
    let bytes = name.as_bytes();
    if bytes.is_empty() || bytes.len() > 128 {
        return false;
    }
    let first = bytes[0];
    if !(first.is_ascii_lowercase() || first.is_ascii_digit()) {
        return false;
    }
    bytes
        .iter()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'-')
}

fn is_valid_file_part(part: &str) -> bool {
    let bytes = part.as_bytes();
    if bytes.is_empty() || part == "." || part == ".." {
        return false;
    }
    let first = bytes[0];
    if !(first.is_ascii_alphanumeric() || first == b'_' || first == b'-') {
        return false;
    }
    bytes.iter().all(|b| {
        b.is_ascii_alphanumeric() || matches!(*b, b'_' | b'.' | b' ' | b'-')
    })
}

fn is_lower_sha256(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

pub fn is_valid_stylesheet_address(address: &str) -> bool {
    let s = address.trim();
    if s.is_empty() {
        return false;
    }
    let lower = s.to_ascii_lowercase();
    if s.contains("..") || lower.contains("%2f") || lower.contains("%5c") || s.contains('\\') {
        return false;
    }
    let Some(rest) = s.strip_prefix("/pages/tool:") else {
        return false;
    };
    let Some((tool, rel)) = rest.split_once('/') else {
        return false;
    };
    if !is_valid_tool_name(tool) || !rel.ends_with(".css") || rel.is_empty() {
        return false;
    }
    rel.split('/').all(is_valid_file_part)
}

pub(crate) fn content_type_for_path(path: &Path) -> Option<&'static str> {
    let ext = path.extension()?.to_str()?.to_ascii_lowercase();
    match ext.as_str() {
        "html" => Some("text/html; charset=utf-8"),
        "css" => Some("text/css; charset=utf-8"),
        "js" | "mjs" => Some("text/javascript; charset=utf-8"),
        "json" => Some("application/json"),
        "svg" => Some("image/svg+xml"),
        "png" => Some("image/png"),
        "webp" => Some("image/webp"),
        "jpeg" | "jpg" => Some("image/jpeg"),
        "ico" => Some("image/x-icon"),
        "woff2" => Some("font/woff2"),
        "wasm" => Some("application/wasm"),
        "txt" => Some("text/plain; charset=utf-8"),
        _ => None,
    }
}

fn is_a2ui_v09(val: &Value) -> bool {
    let Some(arr) = val.as_array() else {
        return false;
    };
    !arr.is_empty()
        && arr.iter().all(|m| {
            m.as_object()
                .and_then(|o| o.get("version"))
                .and_then(|v| v.as_str())
                == Some("v0.9")
        })
}

fn is_symlink_path(p: &Path) -> bool {
    fs::symlink_metadata(p)
        .map(|m| m.file_type().is_symlink())
        .unwrap_or(false)
}

fn tool_roots(state: &ServiceState) -> Vec<PathBuf> {
    let mut out = Vec::new();
    if let Ok(env_dir) = std::env::var("XDIVE_TOOLS_DIR") {
        let trimmed = env_dir.trim();
        if !trimmed.is_empty() {
            out.push(PathBuf::from(trimmed));
        }
    }
    for root in state.discovery_roots_list() {
        let a = root.join("tools");
        if a.is_dir() && !out.contains(&a) {
            out.push(a);
        }
        let b = root.join("Contents/Resources/brain/tools");
        if b.is_dir() && !out.contains(&b) {
            out.push(b);
        }
    }
    out
}

fn find_tool_pages_descriptor(
    state: &ServiceState,
    tool_name: &str,
) -> Option<(PathBuf, PathBuf, Value)> {
    if !is_valid_tool_name(tool_name) {
        return None;
    }
    let tool_id = format!("tool:{tool_name}");
    for tools_root in tool_roots(state) {
        let Ok(root_real) = fs::canonicalize(&tools_root) else {
            continue;
        };
        let tool_candidate = root_real.join(tool_name);
        if is_symlink_path(&tool_candidate) || !tool_candidate.is_dir() {
            continue;
        }
        let Ok(tool_real) = fs::canonicalize(&tool_candidate) else {
            continue;
        };
        if tool_real != tool_candidate {
            continue;
        }
        let card_path = tool_real.join(CARD_NAME);
        if is_symlink_path(&card_path) || !card_path.is_file() {
            continue;
        }
        let Ok(raw_card) = fs::read_to_string(&card_path) else {
            continue;
        };
        let Ok(declaration) = serde_json::from_str::<Value>(&raw_card) else {
            continue;
        };
        let mut row: Option<&Value> = None;
        if let Some(records) = declaration.get("records").and_then(|v| v.as_array()) {
            for rec in records {
                if let Some(payload) = rec.get("payload") {
                    let id_matches = payload.get("id").and_then(|v| v.as_str()) == Some(tool_id.as_str());
                    let has_pages = payload
                        .get("invoke")
                        .and_then(|i| i.get("pages"))
                        .map(|p| p.is_object())
                        .unwrap_or(false);
                    if id_matches && has_pages {
                        row = Some(payload);
                        break;
                    }
                }
            }
        }
        let row = row.unwrap_or(&declaration);
        let Some(pages) = row.get("invoke").and_then(|i| i.get("pages")) else {
            continue;
        };
        if !pages.is_object() {
            continue;
        }
        if pages.get("package").and_then(|v| v.as_str()) != Some(tool_name) {
            continue;
        }
        let Some(folder_name) = pages
            .get("folder")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            continue;
        };
        let folder_parts: Vec<&str> = folder_name.split('/').collect();
        if folder_parts.is_empty() || folder_parts.iter().any(|p| !is_valid_file_part(p)) {
            continue;
        }
        let mut cur = tool_real.clone();
        let mut symlink_found = false;
        for part in &folder_parts {
            cur = cur.join(part);
            if is_symlink_path(&cur) {
                symlink_found = true;
                break;
            }
        }
        if symlink_found || !cur.is_dir() {
            continue;
        }
        let Ok(folder_real) = fs::canonicalize(&cur) else {
            continue;
        };
        if !folder_real.starts_with(&tool_real) {
            continue;
        }
        return Some((tool_real, folder_real, pages.clone()));
    }
    None
}

fn resolve_safe_page_file(
    state: &ServiceState,
    tool_name: &str,
    rel_path: &str,
    raw_url_path: &str,
) -> Option<(PathBuf, String, Value, Option<Value>)> {
    if rel_path.is_empty() {
        return None;
    }
    let raw_lower = raw_url_path.to_ascii_lowercase();
    if raw_lower.contains("%2f") || raw_lower.contains("%5c") || rel_path.contains('\\') {
        return None;
    }
    if rel_path.starts_with('/') {
        return None;
    }
    let parts: Vec<&str> = rel_path.split('/').collect();
    if parts.is_empty() || parts.iter().any(|p| !is_valid_file_part(p)) {
        return None;
    }

    let (_tool_real, folder_real, pages) = find_tool_pages_descriptor(state, tool_name)?;
    let mut cur = folder_real.clone();
    for part in &parts {
        cur = cur.join(part);
        if is_symlink_path(&cur) {
            return None;
        }
    }
    if !cur.is_file() {
        return None;
    }
    let file_real = fs::canonicalize(&cur).ok()?;
    if !file_real.starts_with(&folder_real) || file_real != cur {
        return None;
    }
    let meta = fs::metadata(&file_real).ok()?;
    if meta.len() > MAX_PAGE_BYTES {
        return None;
    }
    let requested = parts.join("/");
    let screen_meta = pages
        .get("screens")
        .and_then(|s| s.get(&requested))
        .filter(|v| v.is_object())
        .cloned();
    Some((file_real, requested, pages, screen_meta))
}

#[derive(Debug, Clone)]
struct ApprovedScreenEntry {
    tool: String,
    path: String,
    made_by: String,
    sha256: String,
    stylesheet: Option<String>,
}

fn load_approved_screen_files(state: &ServiceState) -> Vec<ApprovedScreenEntry> {
    let mut paths = vec![state.data_dir_resolved().join("approved-screen-files.json")];
    if let Ok(env_p) = std::env::var("XDIVE_APPROVED_SCREEN_FILES") {
        let trimmed = env_p.trim();
        if !trimmed.is_empty() {
            paths.insert(0, PathBuf::from(trimmed));
        }
    }
    for root in state.discovery_roots_list() {
        paths.push(root.join("approved-screen-files.json"));
    }

    let mut out = Vec::new();
    for path in paths {
        if !path.is_file() {
            continue;
        }
        let Ok(raw) = fs::read_to_string(&path) else {
            continue;
        };
        let Ok(parsed) = serde_json::from_str::<Value>(&raw) else {
            continue;
        };
        let entries = if let Some(arr) = parsed.as_array() {
            arr.clone()
        } else if let Some(arr) = parsed.get("approvals").and_then(|v| v.as_array()) {
            arr.clone()
        } else {
            continue;
        };
        for entry in entries {
            let Some(obj) = entry.as_object() else {
                continue;
            };
            let raw_tool = obj.get("tool").and_then(|v| v.as_str()).unwrap_or("").trim();
            let norm_tool = if raw_tool.starts_with("tool:") {
                raw_tool.to_string()
            } else if !raw_tool.is_empty() {
                format!("tool:{raw_tool}")
            } else {
                continue;
            };
            let rel = obj
                .get("path")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .trim_start_matches('/')
                .to_string();
            let made_by = obj
                .get("made_by")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            let sha = obj.get("sha256").and_then(|v| v.as_str()).unwrap_or("");
            if rel.is_empty() || made_by.is_empty() || !is_lower_sha256(sha) {
                continue;
            }
            let stylesheet = obj
                .get("stylesheet")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from);
            out.push(ApprovedScreenEntry {
                tool: norm_tool,
                path: rel,
                made_by,
                sha256: sha.to_string(),
                stylesheet,
            });
        }
        // First readable approval file wins
        break;
    }
    out
}

fn accept_custom_screen(
    state: &ServiceState,
    tool: &str,
    path: &str,
    made_by: &str,
    sha256: &str,
) -> Option<ApprovedScreenEntry> {
    if !is_lower_sha256(sha256) {
        return None;
    }
    let norm_tool = if tool.starts_with("tool:") {
        tool.to_string()
    } else {
        format!("tool:{tool}")
    };
    let norm_path = path.trim().trim_start_matches('/');
    let norm_maker = made_by.trim();
    for entry in load_approved_screen_files(state) {
        if entry.tool == norm_tool
            && entry.path == norm_path
            && entry.made_by == norm_maker
            && constant_time_eq(entry.sha256.as_bytes(), sha256.as_bytes())
        {
            return Some(entry);
        }
    }
    None
}

fn level3_csp_header(request_origin: &str, stylesheet: Option<&str>) -> String {
    let style_src = match stylesheet {
        Some(ss) if is_valid_stylesheet_address(ss) => {
            let origin = request_origin.trim_end_matches('/');
            format!("'unsafe-inline' {origin}{ss}")
        }
        _ => "'unsafe-inline'".to_string(),
    };
    format!(
        "sandbox allow-scripts; default-src 'none'; script-src 'unsafe-inline'; style-src {style_src}; img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'self'"
    )
}

fn serve_level3_response(
    state: &ServiceState,
    tool_name: &str,
    rel_path: &str,
    raw_url_path: &str,
    request_origin: &str,
) -> RawHttpResponse {
    let Some((file_real, requested, _pages, screen_meta)) =
        resolve_safe_page_file(state, tool_name, rel_path, raw_url_path)
    else {
        return RawHttpResponse::json_error(
            404,
            json!({ "ok": false, "error": "level3_screen_not_found_or_invalid_path" }),
        );
    };
    let is_html = file_real
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| e.eq_ignore_ascii_case("html"))
        .unwrap_or(false);
    if !is_html {
        return RawHttpResponse::json_error(
            403,
            json!({ "ok": false, "error": "level3_requires_html_document" }),
        );
    }
    let Some(meta) = screen_meta else {
        return RawHttpResponse::json_error(
            403,
            json!({ "ok": false, "error": "level3_not_declared_on_tool_card" }),
        );
    };
    if meta.get("level").and_then(|v| v.as_i64()) != Some(3) {
        return RawHttpResponse::json_error(
            403,
            json!({ "ok": false, "error": "level3_not_declared_on_tool_card" }),
        );
    }
    let made_by = meta
        .get("made_by")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("");
    if made_by.is_empty() {
        return RawHttpResponse::json_error(
            403,
            json!({ "ok": false, "error": "level3_missing_made_by" }),
        );
    }
    let Ok(body) = fs::read(&file_real) else {
        return RawHttpResponse::json_error(
            404,
            json!({ "ok": false, "error": "level3_screen_read_failed" }),
        );
    };
    let live_sha256 = sha256_hex(&body);
    let tool_id = format!("tool:{tool_name}");
    let Some(approval) = accept_custom_screen(state, &tool_id, &requested, made_by, &live_sha256)
    else {
        return RawHttpResponse::json_error(
            403,
            json!({
                "ok": false,
                "error": "level3_sha256_mismatch_or_unapproved",
                "tool": tool_id,
                "path": requested,
                "made_by": made_by,
                "sha256": live_sha256,
            }),
        );
    };

    if let Some(ref ss) = approval.stylesheet {
        if !is_valid_stylesheet_address(ss) {
            return RawHttpResponse::json_error(
                403,
                json!({ "ok": false, "error": "level3_invalid_stylesheet_address" }),
            );
        }
    }

    let csp = level3_csp_header(request_origin, approval.stylesheet.as_deref());
    let mut headers = vec![
        ("Cache-Control".to_string(), "no-store".to_string()),
        ("Content-Security-Policy".to_string(), csp),
        ("Referrer-Policy".to_string(), "no-referrer".to_string()),
        ("X-Content-Type-Options".to_string(), "nosniff".to_string()),
        ("X-Xdive-Screen-Level".to_string(), "3".to_string()),
        ("X-Xdive-Screen-Sha256".to_string(), live_sha256),
    ];
    if let Some(ss) = approval.stylesheet {
        headers.push(("X-Xdive-Screen-Stylesheet".to_string(), ss));
    }
    RawHttpResponse {
        status: 200,
        content_type: "text/html; charset=utf-8".to_string(),
        headers,
        body,
    }
}

/// Dispatch `/pages/tool:{tool_name}/{rel_path}` and `/pages/level3/{tool_name}/{rel_path}`.
/// Returns `Some(RawHttpResponse)` when the path belongs to the `/pages/` namespace.
pub fn try_serve_page(
    state: &ServiceState,
    path: &str,
    raw_target: &str,
    request_origin: &str,
) -> Option<RawHttpResponse> {
    if let Some(rest) = path.strip_prefix("/pages/tool:") {
        let Some((tool_name, rel_path)) = rest.split_once('/') else {
            return Some(RawHttpResponse::plain_404(
                "This tool has no screen at that address.",
                page_security_headers(),
            ));
        };
        let Some((file_real, requested, _pages, screen_meta)) =
            resolve_safe_page_file(state, tool_name, rel_path, raw_target)
        else {
            return Some(RawHttpResponse::plain_404(
                "This tool has no screen at that address.",
                page_security_headers(),
            ));
        };
        let level = screen_meta
            .as_ref()
            .and_then(|m| m.get("level"))
            .and_then(|v| v.as_i64());
        if requested.ends_with(".custom.html") && level != Some(3) {
            return Some(RawHttpResponse::plain_404(
                "This tool has no screen at that address.",
                page_security_headers(),
            ));
        }
        if level == Some(3) {
            return Some(serve_level3_response(
                state,
                tool_name,
                &requested,
                raw_target,
                request_origin,
            ));
        }
        let Some(ctype) = content_type_for_path(&file_real) else {
            return Some(RawHttpResponse::plain_404(
                "This tool has no screen at that address.",
                page_security_headers(),
            ));
        };
        let Ok(body) = fs::read(&file_real) else {
            return Some(RawHttpResponse::plain_404(
                "This tool has no screen at that address.",
                page_security_headers(),
            ));
        };
        if level == Some(2) && ctype == "application/json" {
            let Ok(parsed) = serde_json::from_slice::<Value>(&body) else {
                return Some(RawHttpResponse::plain_404(
                    "This tool has no screen at that address.",
                    page_security_headers(),
                ));
            };
            if !is_a2ui_v09(&parsed) {
                return Some(RawHttpResponse::plain_404(
                    "This tool has no screen at that address.",
                    page_security_headers(),
                ));
            }
        }
        return Some(RawHttpResponse {
            status: 200,
            content_type: ctype.to_string(),
            headers: page_security_headers(),
            body,
        });
    }

    if let Some(rest) = path.strip_prefix("/pages/level3/") {
        let Some((raw_tool, rel_path)) = rest.split_once('/') else {
            return Some(RawHttpResponse::json_error(
                404,
                json!({ "ok": false, "error": "level3_screen_not_found_or_invalid_path" }),
            ));
        };
        let tool_name = raw_tool.strip_prefix("tool:").unwrap_or(raw_tool);
        return Some(serve_level3_response(
            state,
            tool_name,
            rel_path,
            raw_target,
            request_origin,
        ));
    }

    None
}
