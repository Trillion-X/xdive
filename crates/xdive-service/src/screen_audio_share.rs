//! Native Layer Export/Import/Share-Links, Audio Cues, Actor Handoff & PDF Exports.
//!
//! Replaces 15 routes from `screen_layer_bridge.py`:
//! - `POST /api/layers/to-slide`, `POST /api/layers/export`, `POST /api/layers/import`, `POST /api/layers/silence`
//! - `GET/POST /api/layers/share-link`, `DELETE /api/layers/share-link/{token}`
//! - `GET /api/shared/{token}`, `GET /shared/{token}`
//! - `GET/POST /api/sound-effects`, `POST /api/audio/spatial-preview`, `GET/POST /api/audio/mood`
//! - `POST /api/audio/cue`, `POST /api/audio/progress-music`
//! - `POST /api/actors/handoff`
//! - `GET /api/exports/pdf/{export_id}`

use crate::screen_pages::RawHttpResponse;
use crate::state::{now_unix_ms, now_iso_utc, sha256_hex, ServiceState};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::fs;
use std::sync::atomic::{AtomicU64, Ordering};

static NEXT_AS_SEQ: AtomicU64 = AtomicU64::new(1);

fn next_id(prefix: &str) -> String {
    let seq = NEXT_AS_SEQ.fetch_add(1, Ordering::Relaxed);
    format!(
        "{prefix}:{:08x}",
        (now_unix_ms() as u64).wrapping_add(seq) & 0xffff_ffff
    )
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShareLinkGrant {
    pub token: String,
    pub layer_path: String,
    pub permission: String,
    pub created_by: String,
    pub created_at: String,
    pub expires_at: Option<String>,
    pub revoked: bool,
}

#[derive(Debug, Default)]
pub struct AudioShareStore {
    pub silenced_layers: BTreeMap<String, bool>,
    pub share_links: BTreeMap<String, ShareLinkGrant>,
    pub sound_effects: BTreeMap<String, Value>,
    pub work_moods: BTreeMap<String, Value>,
    pub audio_log: Vec<Value>,
    pub handoffs: Vec<Value>,
}

fn persist_json(state: &ServiceState, filename: &str, value: &Value) {
    let dir = state.data_dir_resolved();
    if fs::create_dir_all(&dir).is_err() {
        return;
    }
    let path = dir.join(filename);
    let tmp = dir.join(format!("{filename}.{}.tmp", NEXT_AS_SEQ.fetch_add(1, Ordering::Relaxed)));
    if let Ok(raw) = serde_json::to_string_pretty(value) {
        if fs::write(&tmp, raw).is_ok() {
            let _ = fs::rename(&tmp, &path);
        }
    }
}

fn parse_body_obj(body: &[u8]) -> Result<Map<String, Value>, (u16, Value)> {
    if body.is_empty() {
        return Ok(Map::new());
    }
    let Ok(val) = serde_json::from_slice::<Value>(body) else {
        return Err((400, json!({ "ok": false, "error": "invalid JSON body" })));
    };
    let Some(obj) = val.as_object().cloned() else {
        return Err((400, json!({ "ok": false, "error": "body must be a JSON object" })));
    };
    Ok(obj)
}

fn is_safe_export_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 96
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
        && !id.contains("..")
}

/// Write a valid minimal single-page PDF containing plain ASCII summary lines.
pub fn write_minimal_pdf(state: &ServiceState, export_id: &str, title: &str, lines: &[String]) -> Option<std::path::PathBuf> {
    if !is_safe_export_id(export_id) {
        return None;
    }
    let dir = state.data_dir_resolved().join("exports");
    fs::create_dir_all(&dir).ok()?;
    let path = dir.join(format!("{export_id}.pdf"));

    fn pdf_escape(s: &str) -> String {
        s.chars()
            .filter(|c| c.is_ascii() && !c.is_control())
            .take(96)
            .map(|c| match c {
                '(' => "\\(".to_string(),
                ')' => "\\)".to_string(),
                '\\' => "\\\\".to_string(),
                other => other.to_string(),
            })
            .collect()
    }

    let mut content = String::from("BT\n/F1 14 Tf\n50 750 Td\n");
    content.push_str(&format!("({}) Tj\n/F1 10 Tf\n0 -24 Td\n", pdf_escape(title)));
    for line in lines.iter().take(40) {
        content.push_str(&format!("({}) Tj\n0 -16 Td\n", pdf_escape(line)));
    }
    content.push_str("ET\n");

    let mut pdf = Vec::new();
    pdf.extend_from_slice(b"%PDF-1.4\n");
    let mut offsets = Vec::new();

    let objs = vec![
        "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n".to_string(),
        "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n".to_string(),
        "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>\nendobj\n".to_string(),
        format!(
            "4 0 obj\n<< /Length {} >>\nstream\n{}endstream\nendobj\n",
            content.len(),
            content
        ),
        "5 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n".to_string(),
    ];

    for obj in &objs {
        offsets.push(pdf.len());
        pdf.extend_from_slice(obj.as_bytes());
    }
    let xref_offset = pdf.len();
    pdf.extend_from_slice(format!("xref\n0 {}\n0000000000 65535 f \n", objs.len() + 1).as_bytes());
    for off in offsets {
        pdf.extend_from_slice(format!("{off:010} 00000 n \n").as_bytes());
    }
    pdf.extend_from_slice(
        format!(
            "trailer\n<< /Size {} /Root 1 0 R >>\nstartxref\n{xref_offset}\n%%EOF\n",
            objs.len() + 1
        )
        .as_bytes(),
    );
    fs::write(&path, pdf).ok()?;
    Some(path)
}

/// Serve raw non-JSON routes: `GET /shared/{token}` (HTML) and `GET /api/exports/pdf/{id}` (PDF).
pub fn try_serve_raw_audio_share(state: &ServiceState, path: &str) -> Option<RawHttpResponse> {
    if let Some(token) = path.strip_prefix("/shared/") {
        let token = token.trim();
        let grant = state
            .screen_audio_store()
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .share_links
            .get(token)
            .filter(|g| !g.revoked)
            .cloned();
        let Some(grant) = grant else {
            return Some(RawHttpResponse::plain_404(
                "Shared layer link not found or revoked.",
                vec![("Cache-Control".to_string(), "no-store".to_string())],
            ));
        };
        let safe_token = token
            .chars()
            .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
            .collect::<String>();
        let html = format!(
            "<!doctype html><html><head><meta charset=\"utf-8\"><title>Shared Layer: {}</title>\
             <link rel=\"stylesheet\" href=\"/screen-layer-host.css\"></head>\
             <body><div id=\"screen-layer-root\" data-shared-token=\"{}\"></div>\
             <script>window.__XDIVE_SHARED_TOKEN__=\"{}\";</script>\
             <script src=\"/screen-layer-host.js\"></script></body></html>",
            grant.layer_path, safe_token, safe_token
        );
        return Some(RawHttpResponse {
            status: 200,
            content_type: "text/html; charset=utf-8".to_string(),
            headers: vec![
                ("Cache-Control".to_string(), "no-store".to_string()),
                ("X-Content-Type-Options".to_string(), "nosniff".to_string()),
            ],
            body: html.into_bytes(),
        });
    }

    if let Some(raw_id) = path
        .strip_prefix("/api/exports/pdf/")
        .or_else(|| path.strip_prefix("/v1/exports/pdf/"))
    {
        let clean = raw_id.trim().trim_end_matches(".pdf");
        if !is_safe_export_id(clean) {
            return Some(RawHttpResponse::json_error(
                400,
                json!({ "ok": false, "error": "invalid export id" }),
            ));
        }
        let file_path = state.data_dir_resolved().join("exports").join(format!("{clean}.pdf"));
        let Ok(bytes) = fs::read(&file_path) else {
            return Some(RawHttpResponse::json_error(
                404,
                json!({ "ok": false, "error": format!("export not found: {clean}") }),
            ));
        };
        return Some(RawHttpResponse {
            status: 200,
            content_type: "application/pdf".to_string(),
            headers: vec![
                ("Cache-Control".to_string(), "no-store".to_string()),
                ("X-Content-Type-Options".to_string(), "nosniff".to_string()),
                (
                    "Content-Disposition".to_string(),
                    format!("inline; filename=\"{clean}.pdf\""),
                ),
            ],
            body: bytes,
        });
    }

    None
}

/// Dispatch all JSON layer-share/export/import/silence, audio, and handoff routes.
pub fn dispatch_audio_share_route(
    state: &ServiceState,
    method: &str,
    path: &str,
    body: &[u8],
) -> Option<(u16, Value)> {
    match (method, path) {
        ("POST", "/api/layers/to-slide") | ("POST", "/v1/layers/to-slide") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let lp = obj
                .get("layer_path")
                .and_then(|v| v.as_str())
                .map(String::from)
                .unwrap_or_else(|| state.active_layer_path());
            let title = obj
                .get("title")
                .and_then(|v| v.as_str())
                .unwrap_or(&lp)
                .to_string();
            let items: Vec<Value> = state
                .snapshot_placed_items()
                .into_iter()
                .filter(|it| it.get("layer_path").and_then(|v| v.as_str()) == Some(lp.as_str()))
                .collect();
            let marks: Vec<Value> = state
                .screen_items_store()
                .read()
                .unwrap_or_else(|e| e.into_inner())
                .marks
                .iter()
                .filter(|m| m.get("layer_path").and_then(|v| v.as_str()) == Some(lp.as_str()))
                .cloned()
                .collect();
            let slide = json!({
                "id": next_id("slide"),
                "title": title,
                "layer_path": lp,
                "items": items,
                "marks": marks,
                "created_at": now_iso_utc(),
            });
            state.broadcast_ws(&json!({ "type": "layer:to_slide", "slide": slide }));
            Some((200, json!({ "ok": true, "slide": slide })))
        }
        ("POST", "/api/layers/export") | ("POST", "/v1/layers/export") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let lp = obj
                .get("layer_path")
                .and_then(|v| v.as_str())
                .map(String::from)
                .unwrap_or_else(|| state.active_layer_path());
            let fmt = obj.get("format").or_else(|| obj.get("fmt")).and_then(|v| v.as_str()).unwrap_or("recipe");
            let items: Vec<Value> = state
                .snapshot_placed_items()
                .into_iter()
                .filter(|it| it.get("layer_path").and_then(|v| v.as_str()) == Some(lp.as_str()))
                .collect();
            let marks: Vec<Value> = state
                .screen_items_store()
                .read()
                .unwrap_or_else(|e| e.into_inner())
                .marks
                .iter()
                .filter(|m| m.get("layer_path").and_then(|v| v.as_str()) == Some(lp.as_str()))
                .cloned()
                .collect();
            let export_id = format!("exp-{}", &sha256_hex(format!("{lp}:{}", now_unix_ms()).as_bytes())[..12]);
            let mut download_url = Value::Null;
            if fmt.eq_ignore_ascii_case("pdf") {
                let summary_lines: Vec<String> = items
                    .iter()
                    .map(|it| {
                        format!(
                            "- [{}] {}",
                            it.get("kind").and_then(|v| v.as_str()).unwrap_or("item"),
                            it.get("title").and_then(|v| v.as_str()).unwrap_or("untitled")
                        )
                    })
                    .collect();
                if write_minimal_pdf(state, &export_id, &format!("Layer Export: {lp}"), &summary_lines).is_some() {
                    download_url = Value::String(format!("/api/exports/pdf/{export_id}"));
                }
            }
            let recipe = json!({
                "schema_version": 1,
                "layer_path": lp,
                "format": fmt,
                "exported_at": now_iso_utc(),
                "items": items,
                "marks": marks,
            });
            Some((
                200,
                json!({
                    "ok": true,
                    "export_id": export_id,
                    "format": fmt,
                    "download_url": download_url,
                    "recipe": recipe,
                }),
            ))
        }
        ("POST", "/api/layers/import") | ("POST", "/v1/layers/import") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let recipe = obj.get("recipe").unwrap_or(&Value::Null);
            let target_lp = obj
                .get("layer_path")
                .and_then(|v| v.as_str())
                .or_else(|| recipe.get("layer_path").and_then(|v| v.as_str()))
                .map(String::from)
                .unwrap_or_else(|| state.active_layer_path());
            let actor = obj.get("actor").and_then(|v| v.as_str()).unwrap_or("actor:local");
            state.ensure_layer_exists(&target_lp, actor, None);

            let items_in = obj
                .get("items")
                .or_else(|| recipe.get("items"))
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            let mut imported_items = Vec::new();
            for mut it in items_in {
                if let Some(m) = it.as_object_mut() {
                    let id = m
                        .get("id")
                        .or_else(|| m.get("item_id"))
                        .and_then(|v| v.as_str())
                        .map(String::from)
                        .unwrap_or_else(|| next_id("imp"));
                    m.insert("id".to_string(), Value::String(id.clone()));
                    m.insert("item_id".to_string(), Value::String(id));
                    m.insert("layer_path".to_string(), Value::String(target_lp.clone()));
                }
                let stored = state.upsert_board_item(it);
                imported_items.push(stored);
            }
            let marks_in = obj
                .get("marks")
                .or_else(|| recipe.get("marks"))
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            let imported_marks_count = marks_in.len();
            if !marks_in.is_empty() {
                let mut store = state.screen_items_store().write().unwrap_or_else(|e| e.into_inner());
                for mut mk in marks_in {
                    if let Some(m) = mk.as_object_mut() {
                        m.insert("layer_path".to_string(), Value::String(target_lp.clone()));
                    }
                    store.marks.push(mk);
                }
            }
            state.broadcast_ws(&json!({
                "type": "layer:imported",
                "layer_path": target_lp,
                "imported_items": imported_items.len(),
                "imported_marks": imported_marks_count,
            }));
            Some((
                200,
                json!({
                    "ok": true,
                    "layer_path": target_lp,
                    "imported_items": imported_items.len(),
                    "imported_marks": imported_marks_count,
                    "items": imported_items,
                }),
            ))
        }
        ("POST", "/api/layers/silence") | ("POST", "/v1/layers/silence") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let lp = obj
                .get("layer_path")
                .and_then(|v| v.as_str())
                .map(String::from)
                .unwrap_or_else(|| state.active_layer_path());
            let (silenced, all) = {
                let mut store = state.screen_audio_store().write().unwrap_or_else(|e| e.into_inner());
                let cur = store.silenced_layers.get(&lp).copied().unwrap_or(false);
                let next = obj.get("silenced").and_then(|v| v.as_bool()).unwrap_or(!cur);
                store.silenced_layers.insert(lp.clone(), next);
                (next, store.silenced_layers.clone())
            };
            persist_json(state, "layer-silence.json", &json!(all));
            state.broadcast_ws(&json!({
                "type": "layer:silence",
                "layer_path": lp,
                "silenced": silenced,
                "silenced_layers": all,
            }));
            Some((200, json!({ "ok": true, "layer_path": lp, "silenced": silenced, "silenced_layers": all })))
        }
        ("GET", "/api/layers/share-link") | ("GET", "/v1/layers/share-link") => {
            let links: Vec<ShareLinkGrant> = state
                .screen_audio_store()
                .read()
                .unwrap_or_else(|e| e.into_inner())
                .share_links
                .values()
                .filter(|g| !g.revoked)
                .cloned()
                .collect();
            Some((200, json!({ "ok": true, "share_links": links, "count": links.len() })))
        }
        ("POST", "/api/layers/share-link") | ("POST", "/v1/layers/share-link") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let lp = obj
                .get("layer_path")
                .and_then(|v| v.as_str())
                .map(String::from)
                .unwrap_or_else(|| state.active_layer_path());
            let permission = obj
                .get("permission")
                .and_then(|v| v.as_str())
                .unwrap_or("read")
                .to_string();
            let created_by = obj
                .get("created_by")
                .or_else(|| obj.get("actor"))
                .and_then(|v| v.as_str())
                .unwrap_or("actor:local")
                .to_string();
            let seq = NEXT_AS_SEQ.fetch_add(1, Ordering::Relaxed);
            let seed = format!(
                "{}:{}:{}:{}",
                state.owner_token().unwrap_or("xdive-share"),
                lp,
                now_unix_ms(),
                seq
            );
            let token = format!("sh_{}", &sha256_hex(seed.as_bytes())[..24]);
            let grant = ShareLinkGrant {
                token: token.clone(),
                layer_path: lp.clone(),
                permission,
                created_by,
                created_at: now_iso_utc(),
                expires_at: obj.get("expires_at").and_then(|v| v.as_str()).map(String::from),
                revoked: false,
            };
            let all = {
                let mut store = state.screen_audio_store().write().unwrap_or_else(|e| e.into_inner());
                store.share_links.insert(token.clone(), grant.clone());
                store.share_links.values().cloned().collect::<Vec<_>>()
            };
            persist_json(state, "layer-share-links.json", &json!({ "grants": all }));
            let url = format!("{}/shared/{token}", state.http_url());
            let api_url = format!("{}/api/shared/{token}", state.http_url());
            state.broadcast_ws(&json!({ "type": "share:created", "grant": grant, "url": url }));
            Some((
                200,
                json!({
                    "ok": true,
                    "token": token,
                    "url": url,
                    "api_url": api_url,
                    "grant": grant,
                }),
            ))
        }
        ("DELETE", p)
            if p.starts_with("/api/layers/share-link/") || p.starts_with("/v1/layers/share-link/") =>
        {
            let token = p
                .strip_prefix("/api/layers/share-link/")
                .or_else(|| p.strip_prefix("/v1/layers/share-link/"))
                .unwrap_or("")
                .trim();
            let (found, all) = {
                let mut store = state.screen_audio_store().write().unwrap_or_else(|e| e.into_inner());
                let found = if let Some(g) = store.share_links.get_mut(token) {
                    g.revoked = true;
                    true
                } else {
                    false
                };
                (found, store.share_links.values().cloned().collect::<Vec<_>>())
            };
            if !found {
                return Some((404, json!({ "ok": false, "error": format!("unknown share token: {token}") })));
            }
            persist_json(state, "layer-share-links.json", &json!({ "grants": all }));
            state.broadcast_ws(&json!({ "type": "share:revoked", "token": token }));
            Some((200, json!({ "ok": true, "revoked": true, "token": token })))
        }
        ("GET", p) if p.starts_with("/api/shared/") || p.starts_with("/v1/shared/") => {
            let token = p
                .strip_prefix("/api/shared/")
                .or_else(|| p.strip_prefix("/v1/shared/"))
                .unwrap_or("")
                .trim();
            let grant = state
                .screen_audio_store()
                .read()
                .unwrap_or_else(|e| e.into_inner())
                .share_links
                .get(token)
                .filter(|g| !g.revoked)
                .cloned();
            let Some(grant) = grant else {
                return Some((404, json!({ "ok": false, "error": "shared link not found or revoked" })));
            };
            let items: Vec<Value> = state
                .snapshot_placed_items()
                .into_iter()
                .filter(|it| it.get("layer_path").and_then(|v| v.as_str()) == Some(grant.layer_path.as_str()))
                .collect();
            let marks: Vec<Value> = state
                .screen_items_store()
                .read()
                .unwrap_or_else(|e| e.into_inner())
                .marks
                .iter()
                .filter(|m| m.get("layer_path").and_then(|v| v.as_str()) == Some(grant.layer_path.as_str()))
                .cloned()
                .collect();
            Some((
                200,
                json!({
                    "ok": true,
                    "read_only": grant.permission == "read",
                    "grant": grant,
                    "layer_path": grant.layer_path,
                    "items": items,
                    "marks": marks,
                    "operations": marks,
                }),
            ))
        }
        ("GET", "/api/sound-effects") | ("GET", "/v1/sound-effects") => {
            let store = state.screen_audio_store().read().unwrap_or_else(|e| e.into_inner());
            Some((200, json!({ "ok": true, "sound_effects": store.sound_effects, "audio_log": store.audio_log })))
        }
        ("POST", "/api/sound-effects") | ("POST", "/v1/sound-effects") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let lp = obj
                .get("layer_path")
                .and_then(|v| v.as_str())
                .map(String::from)
                .unwrap_or_else(|| state.active_layer_path());
            let event_name = obj
                .get("event")
                .or_else(|| obj.get("sound"))
                .and_then(|v| v.as_str())
                .unwrap_or("chime")
                .to_string();
            let (silenced, entry) = {
                let mut store = state.screen_audio_store().write().unwrap_or_else(|e| e.into_inner());
                let silenced = store.silenced_layers.get(&lp).copied().unwrap_or(false);
                let entry = json!({
                    "id": next_id("sfx"),
                    "event": event_name,
                    "layer_path": lp,
                    "volume": obj.get("volume").and_then(|v| v.as_f64()).unwrap_or(0.6),
                    "silenced": silenced,
                    "at": now_iso_utc(),
                });
                store.sound_effects.insert(event_name.clone(), entry.clone());
                store.audio_log.push(entry.clone());
                if store.audio_log.len() > 200 {
                    store.audio_log.remove(0);
                }
                (silenced, entry)
            };
            if !silenced {
                state.broadcast_ws(&json!({ "type": "audio:sfx", "sfx": entry }));
            }
            Some((200, json!({ "ok": true, "silenced": silenced, "sfx": entry })))
        }
        ("POST", "/api/audio/spatial-preview") | ("POST", "/v1/audio/spatial-preview") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let x = obj.get("x").and_then(|v| v.as_f64()).unwrap_or(640.0);
            let y = obj.get("y").and_then(|v| v.as_f64()).unwrap_or(400.0);
            let sw = obj.get("surface_width").and_then(|v| v.as_f64()).unwrap_or(1280.0).max(1.0);
            let sh = obj.get("surface_height").and_then(|v| v.as_f64()).unwrap_or(800.0).max(1.0);
            let pan = ((x / sw) * 2.0 - 1.0).clamp(-1.0, 1.0);
            let dist = (((x / sw) - 0.5).powi(2) + ((y / sh) - 0.5).powi(2)).sqrt();
            let gain = (1.0 - dist * 0.5).clamp(0.2, 1.0);
            let spatial = json!({
                "x": x,
                "y": y,
                "pan": (pan * 1000.0).round() / 1000.0,
                "gain": (gain * 1000.0).round() / 1000.0,
                "distance": (dist * 1000.0).round() / 1000.0,
            });
            state.broadcast_ws(&json!({ "type": "audio:spatial_preview", "spatial": spatial }));
            Some((200, json!({ "ok": true, "spatial": spatial })))
        }
        ("GET", "/api/audio/mood") | ("GET", "/v1/audio/mood") => {
            let moods = state.screen_audio_store().read().unwrap_or_else(|e| e.into_inner()).work_moods.clone();
            Some((200, json!({ "ok": true, "work_moods": moods })))
        }
        ("POST", "/api/audio/mood") | ("POST", "/v1/audio/mood") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let lp = obj
                .get("layer_path")
                .and_then(|v| v.as_str())
                .map(String::from)
                .unwrap_or_else(|| state.active_layer_path());
            let mood = obj.get("mood").and_then(|v| v.as_str()).unwrap_or("focus").to_string();
            let entry = json!({
                "mood": mood,
                "layer_path": lp,
                "made_by": obj.get("made_by").or_else(|| obj.get("actor")).and_then(|v| v.as_str()).unwrap_or("actor:local"),
                "updated_at": now_iso_utc(),
            });
            {
                let mut store = state.screen_audio_store().write().unwrap_or_else(|e| e.into_inner());
                store.work_moods.insert(lp.clone(), entry.clone());
            }
            state.broadcast_ws(&json!({ "type": "audio:mood", "layer_path": lp, "mood": entry }));
            Some((200, json!({ "ok": true, "layer_path": lp, "mood": entry })))
        }
        ("POST", "/api/audio/cue") | ("POST", "/v1/audio/cue") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let lp = obj
                .get("layer_path")
                .and_then(|v| v.as_str())
                .map(String::from)
                .unwrap_or_else(|| state.active_layer_path());
            let (silenced, cue) = {
                let mut store = state.screen_audio_store().write().unwrap_or_else(|e| e.into_inner());
                let silenced = store.silenced_layers.get(&lp).copied().unwrap_or(false);
                let cue = json!({
                    "id": next_id("cue"),
                    "cue": obj.get("cue").or_else(|| obj.get("kind")).and_then(|v| v.as_str()).unwrap_or("ping"),
                    "layer_path": lp,
                    "pan": obj.get("pan").and_then(|v| v.as_f64()).unwrap_or(0.0),
                    "volume": obj.get("volume").and_then(|v| v.as_f64()).unwrap_or(0.7),
                    "silenced": silenced,
                    "at": now_iso_utc(),
                });
                store.audio_log.push(cue.clone());
                if store.audio_log.len() > 200 {
                    store.audio_log.remove(0);
                }
                (silenced, cue)
            };
            if !silenced {
                state.broadcast_ws(&json!({ "type": "audio:cue", "cue": cue }));
            }
            Some((200, json!({ "ok": true, "silenced": silenced, "cue": cue })))
        }
        ("POST", "/api/audio/progress-music") | ("POST", "/v1/audio/progress-music") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let progress = obj.get("progress").and_then(|v| v.as_f64()).unwrap_or(0.0).clamp(0.0, 1.0);
            let tier = if progress >= 0.99 {
                "finale"
            } else if progress >= 0.65 {
                "momentum"
            } else if progress >= 0.25 {
                "building"
            } else {
                "calm"
            };
            let ev = json!({
                "progress": progress,
                "tier": tier,
                "layer_path": obj.get("layer_path").and_then(|v| v.as_str()).unwrap_or("/workspace/default"),
                "at": now_iso_utc(),
            });
            state.broadcast_ws(&json!({ "type": "audio:progress_music", "progress_music": ev }));
            Some((200, json!({ "ok": true, "progress": progress, "tier": tier, "progress_music": ev })))
        }
        ("POST", "/api/actors/handoff") | ("POST", "/v1/actors/handoff") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let from_actor = obj.get("from_actor").and_then(|v| v.as_str()).unwrap_or("actor:local");
            let to_actor = obj.get("to_actor").and_then(|v| v.as_str()).unwrap_or("actor:next");
            let lp = obj
                .get("layer_path")
                .and_then(|v| v.as_str())
                .map(String::from)
                .unwrap_or_else(|| state.active_layer_path());
            let handoff = json!({
                "id": next_id("handoff"),
                "from_actor": from_actor,
                "to_actor": to_actor,
                "layer_path": lp,
                "summary": obj.get("summary").and_then(|v| v.as_str()).unwrap_or(""),
                "item_ids": obj.get("item_ids").cloned().unwrap_or_else(|| json!([])),
                "at": now_iso_utc(),
            });
            {
                let mut store = state.screen_audio_store().write().unwrap_or_else(|e| e.into_inner());
                store.handoffs.push(handoff.clone());
            }
            state.broadcast_ws(&json!({ "type": "actor:handoff", "handoff": handoff }));
            Some((200, json!({ "ok": true, "handoff": handoff })))
        }
        _ => None,
    }
}
