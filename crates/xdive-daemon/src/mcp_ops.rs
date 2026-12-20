//! Native arm64 Rust MCP Bridge & Auth Protocol Engine for `xdive-daemon`.
//!
//! Single authority (L101) replacing duplicated pure-Python protocol/auth/framing logic in
//! `src/xdive/mcp/__init__.py`:
//! - `LocalHTTP` Bearer token validation & constant-time Authorization header check
//! - Loopback `127.0.0.1:<port>` bind parsing
//! - Windows loopback endpoint file reader (`control-<port>.json`)
//! - Control-channel JSON request framing (`present`, `call`), response unwrapping, and retry backoff
//! - `xdive_point` instruction quoting & validation, `xdive_listen` result shaping, client kind sanitization
//!
//! Zero extra Cargo dependencies (`std` + `serde_json` only).

use crate::state::constant_time_eq;
use serde_json::{json, Map, Value};
use std::fs;
use std::path::Path;

pub const MCP_TOKEN_ERROR: &str =
    "Set XDIVE_MCP_TOKEN to a random token (32+ printable ASCII characters, no spaces)";

/// Validate `XDIVE_MCP_TOKEN`: >= 32 printable ASCII characters with no spaces (`0x21..=0x7E`).
pub fn validate_http_token(token: &str) -> Result<String, String> {
    if token.len() < 32 || !token.bytes().all(|b| (0x21..=0x7E).contains(&b)) {
        return Err(MCP_TOKEN_ERROR.to_string());
    }
    Ok(format!("Bearer {token}"))
}

/// Constant-time check for exactly one `Authorization` header matching `Bearer <token>`.
pub fn check_bearer_auth(auth_values: &[String], expected_header: &str) -> bool {
    if auth_values.len() != 1 {
        return false;
    }
    constant_time_eq(auth_values[0].as_bytes(), expected_header.as_bytes())
}

/// Parse and enforce `127.0.0.1:<port>` for MCP HTTP mode.
pub fn parse_http_bind(http_spec: &str) -> Result<(String, u16), String> {
    let Some((host, port_raw)) = http_spec.rsplit_once(':') else {
        return Err("MCP HTTP requires 127.0.0.1".to_string());
    };
    if host != "127.0.0.1" {
        return Err("MCP HTTP requires 127.0.0.1".to_string());
    }
    let port_i64 = port_raw
        .trim()
        .parse::<i64>()
        .map_err(|_| format!("invalid literal for int() with base 10: '{port_raw}'"))?;
    if !(0..=65535).contains(&port_i64) {
        return Err(format!("invalid MCP HTTP port: {port_i64}"));
    }
    Ok((host.to_string(), port_i64 as u16))
}

/// Read and validate a Windows control endpoint JSON file (`{"port": int, "token": str}`).
pub fn read_windows_endpoint(path: &Path) -> Option<Value> {
    let raw = fs::read_to_string(path).ok()?;
    let parsed: Value = serde_json::from_str(&raw).ok()?;
    let obj = parsed.as_object()?;
    let port = match obj.get("port")? {
        Value::Number(n) => n.as_i64()?,
        Value::String(s) => s.trim().parse::<i64>().ok()?,
        _ => return None,
    };
    let token = obj.get("token")?.as_str()?;
    Some(json!({
        "port": port,
        "token": token,
    }))
}

/// Sanitize MCP `clientInfo.name` (truncate to 64 Unicode chars; None if empty).
pub fn sanitize_client_kind(raw: Option<&str>) -> Option<String> {
    let name = raw?;
    if name.is_empty() {
        return None;
    }
    Some(name.chars().take(64).collect())
}

/// Compute exponential backoff delay for `Bridge.stay_present`.
pub fn next_backoff(delay: f64, max_retry_s: f64) -> f64 {
    let doubled = delay * 2.0;
    if doubled < max_retry_s {
        doubled
    } else {
        max_retry_s
    }
}

/// Build a newline-terminated JSON control request payload for `present` or `call`.
pub fn build_control_request(
    op: &str,
    client: &str,
    kind: Option<&str>,
    where_map: &Value,
    extra: Option<&Map<String, Value>>,
    token: Option<&str>,
) -> String {
    let mut obj = Map::new();
    obj.insert("op".to_string(), Value::String(op.to_string()));
    obj.insert("client".to_string(), Value::String(client.to_string()));
    obj.insert(
        "kind".to_string(),
        kind.map(|s| Value::String(s.to_string())).unwrap_or(Value::Null),
    );
    obj.insert("where".to_string(), where_map.clone());
    if let Some(map) = extra {
        for (k, v) in map {
            obj.insert(k.clone(), v.clone());
        }
    }
    if let Some(tok) = token {
        obj.insert("token".to_string(), Value::String(tok.to_string()));
    }
    let mut encoded = serde_json::to_string(&Value::Object(obj)).unwrap_or_else(|_| "{}".to_string());
    encoded.push('\n');
    encoded
}

/// Parse & unwrap a control-socket response line with exact stale-Windows-token semantics.
pub fn unwrap_control_response(raw_line: &str, has_token: bool) -> Result<Value, String> {
    let parsed: Value =
        serde_json::from_str(raw_line).map_err(|e| format!("invalid control response: {e}"))?;
    let Some(obj) = parsed.as_object() else {
        return Ok(json!({ "handled": false, "value": Value::Null }));
    };
    if has_token && obj.get("error").and_then(|v| v.as_str()) == Some("unauthorized") {
        // Endpoint file from an older run: fall back to the local session.
        return Ok(json!({ "handled": false, "value": Value::Null }));
    }
    if let Some(err) = obj.get("error") {
        let msg = match err {
            Value::String(s) => s.clone(),
            other => other.to_string(),
        };
        return Err(msg);
    }
    if let Some(val) = obj.get("value") {
        return Ok(json!({ "handled": true, "value": val }));
    }
    Ok(json!({ "handled": false, "value": Value::Null }))
}

/// Validate and quote a `point "..."` command line for `xdive_point`.
pub fn format_point_line(instruction: &str) -> Result<String, String> {
    let trimmed = instruction.trim();
    if trimmed.is_empty() {
        return Err("point needs an instruction, e.g. 'Click the \"Apply\" button'".to_string());
    }
    let quoted = trimmed.replace('\\', "\\\\").replace('"', "\\\"");
    Ok(format!("point \"{quoted}\""))
}

/// Shape `xdive_listen` return dict identically to Python `mcp/__init__.py`.
pub fn format_listen_result(heard: Option<&Value>, background: bool) -> Value {
    if background {
        return json!({ "heard": false, "background": true });
    }
    if let Some(Value::Object(map)) = heard {
        if !map.is_empty() {
            let mut out = Map::new();
            out.insert("heard".to_string(), Value::Bool(true));
            for (k, v) in map {
                out.insert(k.clone(), v.clone());
            }
            return Value::Object(out);
        }
    }
    json!({ "heard": false })
}

// ------------------------------------------------------------------ Unified FFI Dispatcher

pub fn dispatch_mcp_op(op: &str, req: &Value) -> Option<Value> {
    match op {
        "mcp_validate_token" => {
            let token = req.get("token").and_then(|v| v.as_str()).unwrap_or("");
            match validate_http_token(token) {
                Ok(expected) => Some(json!({ "ok": true, "expected": expected })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "mcp_check_bearer_auth" => {
            let values: Vec<String> = req
                .get("values")
                .and_then(|v| v.as_array())
                .map(|a| {
                    a.iter()
                        .filter_map(|x| x.as_str().map(String::from))
                        .collect()
                })
                .unwrap_or_default();
            let expected = req.get("expected").and_then(|v| v.as_str()).unwrap_or("");
            Some(json!({ "ok": true, "authorized": check_bearer_auth(&values, expected) }))
        }
        "mcp_parse_http_bind" => {
            let http = req.get("http").and_then(|v| v.as_str()).unwrap_or("");
            match parse_http_bind(http) {
                Ok((host, port)) => Some(json!({ "ok": true, "host": host, "port": port })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "mcp_read_windows_endpoint" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            let ep = if path.is_empty() {
                None
            } else {
                read_windows_endpoint(Path::new(path))
            };
            Some(json!({ "ok": true, "endpoint": ep }))
        }
        "mcp_sanitize_client_kind" => {
            let raw = req.get("name").and_then(|v| v.as_str());
            Some(json!({ "ok": true, "kind": sanitize_client_kind(raw) }))
        }
        "mcp_next_backoff" => {
            let delay = req.get("delay").and_then(|v| v.as_f64()).unwrap_or(0.1);
            let max_retry_s = req.get("max_retry_s").and_then(|v| v.as_f64()).unwrap_or(2.0);
            Some(json!({ "ok": true, "delay": next_backoff(delay, max_retry_s) }))
        }
        "mcp_build_control_request" => {
            let req_op = req.get("req_op").and_then(|v| v.as_str()).unwrap_or("");
            let client = req.get("client").and_then(|v| v.as_str()).unwrap_or("");
            let kind = req.get("kind").and_then(|v| v.as_str());
            let where_map = req.get("where").unwrap_or(&Value::Null);
            let extra = req.get("extra").and_then(|v| v.as_object());
            let token = req.get("token").and_then(|v| v.as_str());
            let line = build_control_request(req_op, client, kind, where_map, extra, token);
            Some(json!({ "ok": true, "line": line }))
        }
        "mcp_unwrap_control_response" => {
            let raw_line = req.get("raw_line").and_then(|v| v.as_str()).unwrap_or("");
            let has_token = req.get("has_token").and_then(|v| v.as_bool()).unwrap_or(false);
            match unwrap_control_response(raw_line, has_token) {
                Ok(mut res) => {
                    if let Some(obj) = res.as_object_mut() {
                        obj.insert("ok".to_string(), Value::Bool(true));
                    }
                    Some(res)
                }
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "mcp_format_point" => {
            let instruction = req.get("instruction").and_then(|v| v.as_str()).unwrap_or("");
            match format_point_line(instruction) {
                Ok(line) => Some(json!({ "ok": true, "line": line })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "mcp_format_listen_result" => {
            let heard = req.get("heard");
            let background = req
                .get("background")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            Some(json!({ "ok": true, "result": format_listen_result(heard, background) }))
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mcp_token_and_bearer_auth_enforce_exact_rules() {
        assert!(validate_http_token("short").is_err());
        assert!(validate_http_token(&format!("{} {}", "a".repeat(20), "b".repeat(20))).is_err());
        assert!(validate_http_token(&format!("{}\n", "a".repeat(32))).is_err());
        let good = "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6";
        let expected = validate_http_token(good).unwrap();
        assert_eq!(expected, format!("Bearer {good}"));
        assert!(check_bearer_auth(&[expected.clone()], &expected));
        assert!(!check_bearer_auth(&[expected.clone(), expected.clone()], &expected));
        assert!(!check_bearer_auth(&["Bearer wrong".to_string()], &expected));
        assert!(!check_bearer_auth(&[], &expected));
    }

    #[test]
    fn mcp_point_bind_and_control_framing_match_python_contract() {
        assert_eq!(
            format_point_line(r#"  Click the "Apply" \ button  "#).unwrap(),
            r#"point "Click the \"Apply\" \\ button""#
        );
        assert!(format_point_line("   ").is_err());

        assert_eq!(parse_http_bind("127.0.0.1:8766").unwrap(), ("127.0.0.1".to_string(), 8766));
        assert!(parse_http_bind("0.0.0.0:8766").is_err());

        let req_line = build_control_request(
            "listen",
            "mcp_1234",
            Some("claude-code"),
            &json!({"CODEX_THREAD_ID": "t1"}),
            Some(json!({"timeout_s": 30, "name": "nova"}).as_object().unwrap()),
            Some("tok123"),
        );
        assert!(req_line.ends_with('\n'));
        let parsed: Value = serde_json::from_str(&req_line).unwrap();
        assert_eq!(parsed["op"], "listen");
        assert_eq!(parsed["token"], "tok123");
        assert_eq!(parsed["name"], "nova");

        // Stale Windows token fallback
        let stale = unwrap_control_response(r#"{"error":"unauthorized"}"#, true).unwrap();
        assert_eq!(stale["handled"], false);
        assert!(unwrap_control_response(r#"{"error":"unauthorized"}"#, false).is_err());
        let ok = unwrap_control_response(r#"{"value":{"ok":true}}"#, false).unwrap();
        assert_eq!(ok["handled"], true);
        assert_eq!(ok["value"]["ok"], true);

        assert_eq!(format_listen_result(None, true), json!({"heard": false, "background": true}));
        assert_eq!(format_listen_result(None, false), json!({"heard": false}));
        assert_eq!(
            format_listen_result(Some(&json!({"text": "hi"})), false),
            json!({"heard": true, "text": "hi"})
        );
    }
}
