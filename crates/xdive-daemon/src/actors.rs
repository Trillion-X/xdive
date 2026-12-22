//! Native arm64 Rust engine for actor row normalization, seat voice overlay, protocol
//! shaping, and fixture loading (`src/xdive/actors.py`).

use serde_json::{json, Map, Value};
use std::fs;
use std::path::Path;

fn non_empty_str<'a>(val: Option<&'a Value>) -> Option<&'a str> {
    val.and_then(|v| v.as_str()).filter(|s| !s.is_empty())
}

fn truthy_value_str<'a>(val: Option<&'a Value>) -> Option<&'a str> {
    val.and_then(|v| v.as_str()).filter(|s| !s.is_empty())
}

pub fn route_where(session: &str, provider: &str, settings: &Value) -> Value {
    if session.is_empty() {
        return Value::Null;
    }
    let env_name = settings
        .get("session_env")
        .and_then(|v| v.as_object())
        .and_then(|m| m.get(provider))
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty());
    match env_name {
        Some(env) => json!({ env: session }),
        None => Value::Null,
    }
}

pub fn normalize_actor_rows(
    producer_rows: &[Value],
    settings: &Value,
    seats_by_session: Option<&Map<String, Value>>,
    formatted_times: Option<&Map<String, Value>>,
) -> Vec<Value> {
    let missing = settings
        .get("words")
        .and_then(|v| v.as_object())
        .and_then(|w| w.get("not_recorded"))
        .and_then(|v| v.as_str())
        .unwrap_or("not recorded");

    let mut rows = Vec::with_capacity(producer_rows.len());
    for row in producer_rows {
        let Some(obj) = row.as_object() else {
            continue;
        };
        let raw_session = truthy_value_str(obj.get("session_id"));
        let seat = raw_session
            .and_then(|sid| seats_by_session.and_then(|m| m.get(sid)))
            .and_then(|v| v.as_object());

        let session = raw_session.unwrap_or(missing);
        let provider = truthy_value_str(obj.get("provider")).unwrap_or(missing);

        let voice = seat
            .and_then(|s| s.get("voice"))
            .filter(|v| !v.is_null() && v.as_str() != Some(""))
            .or_else(|| obj.get("voice"))
            .cloned()
            .unwrap_or(Value::Null);

        let voice_picked = seat
            .and_then(|s| s.get("voice_picked_by_user"))
            .or_else(|| obj.get("voice_picked_by_user"))
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

        let voice_tier = seat
            .and_then(|s| non_empty_str(s.get("voice_tier")))
            .or_else(|| non_empty_str(obj.get("voice_tier")));

        let name = seat
            .and_then(|s| non_empty_str(s.get("name")))
            .or_else(|| non_empty_str(obj.get("name")))
            .unwrap_or(missing);

        let chat = non_empty_str(obj.get("id")).unwrap_or(missing);
        let computer = non_empty_str(obj.get("computer")).unwrap_or(missing);
        let model = non_empty_str(obj.get("model")).unwrap_or(missing);
        let working_on = obj.get("working_on").cloned().unwrap_or(Value::Null);
        let route = obj.get("route").cloned().unwrap_or(Value::Null);

        let last_active = match non_empty_str(obj.get("last_active_at")) {
            Some(stamp) => formatted_times
                .and_then(|m| m.get(stamp))
                .cloned()
                .unwrap_or_else(|| Value::String(stamp.to_string())),
            None => Value::Null,
        };

        let mut entry = Map::new();
        entry.insert("name".to_string(), Value::String(name.to_string()));
        entry.insert("chat".to_string(), Value::String(chat.to_string()));
        entry.insert("session".to_string(), Value::String(session.to_string()));
        entry.insert("computer".to_string(), Value::String(computer.to_string()));
        entry.insert("model".to_string(), Value::String(model.to_string()));
        entry.insert("provider".to_string(), Value::String(provider.to_string()));
        entry.insert("voice".to_string(), voice);
        entry.insert("working_on".to_string(), working_on);
        entry.insert("last_active".to_string(), last_active);
        entry.insert("route".to_string(), route);
        entry.insert(
            "route_where".to_string(),
            route_where(session, provider, settings),
        );

        if voice_picked || voice_tier.is_some() {
            entry.insert("voice_picked_by_user".to_string(), Value::Bool(voice_picked));
            if let Some(vt) = voice_tier {
                entry.insert("voice_tier".to_string(), Value::String(vt.to_string()));
            }
        }
        rows.push(Value::Object(entry));
    }
    rows
}

pub fn shape_rows(rows: &[Value]) -> Vec<Value> {
    rows.iter()
        .filter_map(|row| {
            let obj = row.as_object()?;
            let id = obj.get("chat").cloned().unwrap_or(Value::Null);
            let name = obj.get("name").cloned().unwrap_or(Value::Null);
            let voice = obj.get("voice").cloned().unwrap_or(Value::Null);
            let working_on = obj.get("working_on").cloned().unwrap_or(Value::Null);
            Some(json!({
                "id": id,
                "name": name,
                "voice": voice,
                "working_on": working_on,
                "speaking": false,
            }))
        })
        .collect()
}

pub fn read_brain_fixture(path: &Path) -> Result<Vec<Value>, String> {
    let raw = fs::read_to_string(path).map_err(|e| format!("failed to read actors fixture: {e}"))?;
    let mut parsed: Vec<Value> =
        serde_json::from_str(&raw).map_err(|e| format!("invalid actors fixture json: {e}"))?;
    for row in &mut parsed {
        if let Some(obj) = row.as_object_mut() {
            if !obj.contains_key("voice") {
                obj.insert("voice".to_string(), Value::Null);
            }
        }
    }
    Ok(parsed)
}

pub fn dispatch_actors_op(op: &str, req: &Value) -> Option<Value> {
    match op {
        "actors_normalize_rows" => {
            let producer_rows = req
                .get("producer_rows")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            let settings = req.get("settings").unwrap_or(&Value::Null);
            let seats = req.get("seats_by_session").and_then(|v| v.as_object());
            let times = req.get("formatted_times").and_then(|v| v.as_object());
            Some(json!({
                "ok": true,
                "rows": normalize_actor_rows(&producer_rows, settings, seats, times),
            }))
        }
        "actors_shape_rows" => {
            let rows = req
                .get("rows")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            Some(json!({
                "ok": true,
                "actors": shape_rows(&rows),
            }))
        }
        "actors_read_fixture" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            if path.is_empty() {
                return Some(json!({ "ok": false, "error": "path is required" }));
            }
            match read_brain_fixture(Path::new(path)) {
                Ok(rows) => Some(json!({ "ok": true, "rows": rows })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        _ => None,
    }
}

pub fn clean_human_actor_name(raw: &str) -> Option<String> {
    let mut cleaned = raw.trim().to_string();
    if cleaned.is_empty() {
        return None;
    }
    let lower = cleaned.to_ascii_lowercase();
    if lower.starts_with("mcp_")
        || lower.starts_with("actor:")
        || (cleaned.len() >= 8 && cleaned.chars().all(|c| c.is_ascii_hexdigit()))
    {
        return None;
    }
    for prefix in ["present:", "ai:", "proc:", "live:"] {
        if cleaned.to_ascii_lowercase().starts_with(prefix) {
            cleaned = cleaned[prefix.len()..].trim().to_string();
        }
    }
    if let Some((_, tail)) = cleaned.split_once('#') {
        let t = tail.trim();
        if !t.is_empty() {
            cleaned = t.to_string();
        }
    }
    if cleaned.is_empty() || cleaned.contains(':') || cleaned.contains('/') || cleaned.contains('_') {
        return None;
    }
    let l = cleaned.to_ascii_lowercase();
    if matches!(
        l.as_str(),
        "xdive" | "system" | "unknown" | "local" | "default" | "agent" | "worker"
    ) {
        return None;
    }
    if cleaned == l {
        let mut chars = cleaned.chars();
        if let Some(first) = chars.next() {
            return Some(format!("{}{}", first.to_uppercase(), chars.as_str()));
        }
    }
    Some(cleaned)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::{DaemonConfig, DaemonState};
    use std::sync::atomic::{AtomicU64, Ordering};

    static TEST_SEQ: AtomicU64 = AtomicU64::new(1);

    fn make_isolated_test_state() -> DaemonState {
        let seq = TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "xdive-actors-state-test-{}-{seq}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let mut cfg = DaemonConfig::default();
        cfg.socket_path = dir.join("control.sock");
        cfg.http_port = 0;
        cfg.enable_native_engines = false;
        cfg.auto_approve_rules_path = dir.join("auto-approve-rules.json");
        DaemonState::new(cfg)
    }

    #[test]
    fn clean_human_actor_name_rejects_raw_socket_ids() {
        assert_eq!(clean_human_actor_name("mcp_21f46cfc5ea44722"), None);
        assert_eq!(clean_human_actor_name("5bab9ceb"), None);
        assert_eq!(
            clean_human_actor_name("present:t3-ada#ada"),
            Some("Ada".to_string())
        );
    }

    #[test]
    fn list_actors_listener_rows_always_include_speaking_boolean_for_swift_decoding() {
        let state = make_isolated_test_state();
        state
            .register_present(
                "t3-neon-5bab9ceb#neon",
                json!({ "name": "Neon", "provider": "antigravity" })
                    .as_object()
                    .unwrap(),
            )
            .expect("register present listener");
        let listed = state.list_actors(None);
        let actors = listed["actors"].as_array().expect("actors array");
        let neon = actors
            .iter()
            .find(|a| a.get("id").and_then(|v| v.as_str()) == Some("t3-neon-5bab9ceb#neon"))
            .expect("registered Neon actor must appear in list_actors");
        assert_eq!(neon.get("speaking").and_then(|v| v.as_bool()), Some(false));
    }

    #[test]
    fn normalize_and_shape_rows_preserve_seats_voices_and_route_where() {
        let settings = json!({
            "words": { "not_recorded": "not recorded" },
            "session_env": { "codex": "CODEX_SESSION_ID", "claude": "CLAUDE_CODE_SESSION_ID" }
        });
        let producer = vec![
            json!({
                "id": "chat:1",
                "session_id": "session:a1",
                "provider": "codex",
                "working_on": "tests"
            }),
            json!({
                "id": "chat:2",
                "session_id": "session:a2",
                "provider": "claude",
                "working_on": "review"
            }),
        ];
        let seats = json!({
            "session:a1": {
                "name": "Alec",
                "voice": "record:voice:kokoro-am_adam",
                "voice_picked_by_user": true,
                "voice_tier": "local"
            },
            "session:a2": {
                "name": "Lisa",
                "voice": "record:voice:kokoro-af_bella"
            }
        });
        let rows = normalize_actor_rows(&producer, &settings, seats.as_object(), None);
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0]["name"], "Alec");
        assert_eq!(rows[0]["voice"], "record:voice:kokoro-am_adam");
        assert_eq!(rows[0]["voice_picked_by_user"], true);
        assert_eq!(rows[0]["voice_tier"], "local");
        assert_eq!(rows[0]["route_where"]["CODEX_SESSION_ID"], "session:a1");
        assert_eq!(rows[0]["computer"], "not recorded");

        let shaped = shape_rows(&rows);
        assert_eq!(shaped[0]["id"], "chat:1");
        assert_eq!(shaped[0]["speaking"], false);
        assert_eq!(shaped[1]["voice"], "record:voice:kokoro-af_bella");
    }

    #[test]
    fn read_brain_fixture_injects_default_null_voice() {
        let dir = std::env::temp_dir().join(format!("xdive-actors-test-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let file = dir.join("actors.json");
        fs::write(&file, r#"[{"chat":"c1","name":"Alec","working_on":"x"}]"#).unwrap();
        let rows = read_brain_fixture(&file).unwrap();
        assert_eq!(rows.len(), 1);
        assert!(rows[0].as_object().unwrap().contains_key("voice"));
        assert!(rows[0]["voice"].is_null());
        let _ = fs::remove_dir_all(&dir);
    }
}
