//! Standalone offline multi-turn session harness (`xdive-local-session`).
//!
//! Pillar 1 (L244 / Harness Split): xDive itself holds ZERO custom conversation memory.
//! When no cloud/IDE harness is chosen, local voice peers route here as a real external harness
//! binary backed by durable JSONL session files in `${XDIVE_LOCAL_SESSIONS_DIR:-~/.xdive/local-sessions}`.
//!
//! - `--new` / `--title <title>`: create a new session ID and execute turn 1 from stdin.
//! - `--session <id>`: load existing JSONL history for `<id>`, send full multi-turn `messages[]`
//!   to `${XDIVE_LOCAL_LLM_URL}` (OpenAI-compatible `/v1/chat/completions`), persist both user and
//!   assistant records on success, or return a structured error JSON (`is_error: true`) and exit 1
//!   without writing a fake assistant reply when the endpoint is unconfigured or unreachable.

use serde_json::{json, Value};
use std::env;
use std::fs::{self, OpenOptions};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use xdive_daemon::endpoint_cfg::{simple_json_request, NoAnswer};

fn now_epoch_ms() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0)
}

fn sanitize_session_id(raw: &str) -> String {
    let cleaned: String = raw
        .trim()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
        .take(128)
        .collect();
    if cleaned.is_empty() || cleaned.starts_with('.') {
        format!("local-sess-{}-{}", now_epoch_ms(), std::process::id())
    } else {
        cleaned
    }
}

fn sessions_dir(override_dir: Option<&str>) -> PathBuf {
    if let Some(d) = override_dir.map(str::trim).filter(|s| !s.is_empty()) {
        return PathBuf::from(d);
    }
    if let Ok(d) = env::var("XDIVE_LOCAL_SESSIONS_DIR") {
        let trimmed = d.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed);
        }
    }
    env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
        .join(".xdive")
        .join("local-sessions")
}

fn load_history(path: &Path) -> Vec<Value> {
    let Ok(raw) = fs::read_to_string(path) else {
        return Vec::new();
    };
    raw.lines()
        .filter(|l| !l.trim().is_empty())
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .filter(|v| v.is_object())
        .collect()
}

fn append_record(path: &Path, record: &Value) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut file = OpenOptions::new().create(true).append(true).open(path)?;
    let line = serde_json::to_string(record).unwrap_or_else(|_| "{}".to_string());
    writeln!(file, "{line}")?;
    file.flush()
}

/// Who gets to read what is said here: the model and its server, without what may be secret in an address.
fn reader(url: &str, model: &str) -> String {
    let place = url.split(['?', '#']).next().unwrap_or_default();
    let place = place.split_once("://").map_or(place, |(_, place)| place);
    let (host, path) = place.split_once('/').unwrap_or((place, ""));
    format!("{model} at {}/{path}", host.rsplit('@').next().unwrap_or_default())
}

/// Why there is no answer: the words for a log, and what xDive needs to say it to a person.
struct NoReply {
    message: String,
    why: &'static str,
    status: Option<u16>,
}

impl NoReply {
    fn broken(message: String) -> Self {
        Self { message, why: "broke", status: None }
    }

    fn refuses_the_picture(&self) -> bool {
        self.status.is_some_and(|status| xdive_daemon::voice::thinks_with::refuses_the_picture(status, &self.message))
    }
}

/// Some servers send back what they were asked. A picture of somebody's screen is nothing for a log.
fn without_pictures(said: &str) -> String {
    let is_picture = |c: char| c.is_ascii_alphanumeric() || "/\\+=:;,".contains(c);
    let mut parts = said.split("data:image");
    let first = parts.next().unwrap_or_default().to_string();
    parts.fold(first, |kept, part| kept + "(the picture)" + part.trim_start_matches(is_picture))
}

fn try_local_openai_chat(endpoint_url: &str, model: &str, messages: &[Value]) -> Result<String, NoReply> {
    let body = serde_json::to_string(&json!({
        "model": model,
        "messages": messages,
        "stream": false,
    }))
    .map_err(|e| NoReply::broken(format!("failed to serialize chat request: {e}")))?;

    let mut owned_headers: Vec<(String, String)> = Vec::new();
    if let Ok(raw_headers) = env::var("XDIVE_LOCAL_LLM_HEADERS_JSON") {
        if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(&raw_headers) {
            for (k, v) in map {
                if let Some(vs) = v.as_str() {
                    owned_headers.push((k, vs.to_string()));
                }
            }
        }
    }
    if let Ok(api_key) = env::var("XDIVE_LOCAL_LLM_API_KEY") {
        let trimmed = api_key.trim();
        if !trimmed.is_empty() {
            owned_headers.push(("Authorization".to_string(), format!("Bearer {trimmed}")));
        }
    }
    let header_refs: Vec<(&str, &str)> = owned_headers
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect();

    let (status_code, body_str) = simple_json_request(
        endpoint_url.trim(),
        "POST",
        &body,
        &header_refs,
        Duration::from_secs(60),
    )
    .map_err(|err| NoReply {
        why: match err { NoAnswer::NotThere(_) => "not_there", NoAnswer::TooSlow => "too_slow", NoAnswer::Broke(_) => "broke" },
        message: format!("{err:?}"),
        status: None,
    })?;

    if !(200..300).contains(&status_code) {
        let error: Value = serde_json::from_str(&body_str).unwrap_or_default();
        let why = match (error["error"]["type"].as_str(), error["error"]["code"].as_str()) {
            (Some("xdive_local_model"), Some("missing")) => "missing",
            (Some("xdive_local_model"), Some("load")) => "load",
            (Some("xdive_local_model"), Some("local_answer")) => "local_answer",
            (Some("xdive_local_model"), Some("empty")) => "empty",
            _ => "refused",
        };
        return Err(NoReply { message: format!("local LLM HTTP {status_code}: {}", without_pictures(body_str.trim())), why, status: Some(status_code) });
    }
    let parsed: Value = serde_json::from_str(body_str.trim())
        .map_err(|e| NoReply::broken(format!("invalid JSON from local LLM server: {e}")))?;
    parsed
        .pointer("/choices/0/message/content")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .ok_or_else(|| NoReply { message: "local LLM response missing choices[0].message.content".to_string(), why: "empty", status: None })
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let mut session_arg: Option<String> = None;
    let mut title_arg: Option<String> = None;
    let mut dir_arg: Option<String> = None;
    let mut force_new = false;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--session" | "-s" => {
                if i + 1 < args.len() {
                    session_arg = Some(args[i + 1].clone());
                    i += 1;
                }
            }
            "--title" | "-t" => {
                if i + 1 < args.len() {
                    title_arg = Some(args[i + 1].clone());
                    i += 1;
                }
            }
            "--sessions-dir" => {
                if i + 1 < args.len() {
                    dir_arg = Some(args[i + 1].clone());
                    i += 1;
                }
            }
            "--new" => {
                force_new = true;
            }
            _ => {}
        }
        i += 1;
    }

    let mut stdin_buf = String::new();
    let _ = io::stdin().read_to_string(&mut stdin_buf);
    // xDive sends more than the words: how to talk, and what stands on the screen. Anybody else sends the words.
    let asks: Value = env::var_os("XDIVE_LOCAL_SESSION_ASKS").and_then(|_| serde_json::from_str(&stdin_buf).ok()).unwrap_or_default();
    let user_text = asks["words"].as_str().unwrap_or(&stdin_buf).trim().to_string();

    let session_id = if force_new {
        sanitize_session_id("")
    } else {
        match session_arg.as_deref() {
            Some(s) if !s.trim().is_empty() => sanitize_session_id(s),
            _ => sanitize_session_id(""),
        }
    };

    let dir = sessions_dir(dir_arg.as_deref());
    let history_path = dir.join(format!("{session_id}.jsonl"));
    let mut history = load_history(&history_path);

    let llm_url = match env::var("XDIVE_LOCAL_LLM_URL")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
    {
        Some(url) => url,
        None => {
            let err_out = json!({
                "session_id": session_id,
                "ok": false,
                "is_error": true,
                "error": "E_LOCAL_LLM_NOT_CONFIGURED",
                "why": "nobody",
                "message": "No local LLM endpoint configured (set XDIVE_LOCAL_LLM_URL to an OpenAI-compatible /v1/chat/completions server).",
                "history_path": history_path.to_string_lossy(),
            });
            println!("{err_out}");
            std::process::exit(1);
        }
    };

    let model = env::var("XDIVE_LOCAL_LLM_MODEL")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "local-default".to_string());
    let to = reader(&llm_url, &model);

    let prior_user_turns: Vec<String> = history
        .iter()
        .filter(|r| r.get("role").and_then(Value::as_str) == Some("user"))
        .filter_map(|r| r.get("content").and_then(Value::as_str).map(String::from))
        .collect();

    let user_rec = if !user_text.is_empty() {
        let rec = json!({
            "role": "user",
            "content": user_text,
            "to": to,
            "title": title_arg,
            "ts_ms": now_epoch_ms() as u64,
        });
        history.push(rec.clone());
        Some(rec)
    } else {
        None
    };

    // Each model reads only what was said to it. Whoever talked with one on their own computer and then picks a company's gives that one nothing of it.
    let messages: Vec<Value> = history
        .iter()
        .filter(|r| r["to"] == to)
        .filter_map(|r| {
            let role = r.get("role")?.as_str()?;
            let content = r.get("content")?.as_str()?;
            Some(json!({ "role": role, "content": content }))
        })
        .collect();

    // Only this question has a picture, and nothing keeps it. `how` tells the model whether it sees.
    let question = |picture: &Value| {
        let how = picture["how"].as_str().or(asks["how"].as_str());
        let mut all: Vec<Value> = how.map(|how| json!({ "role": "system", "content": how })).into_iter().chain(messages.iter().cloned()).collect();
        if let (Some(url), Some(last)) = (picture["url"].as_str(), all.last_mut()) {
            last["content"] = json!([{ "type": "text", "text": user_text }, { "type": "image_url", "image_url": { "url": url } }]);
        }
        all
    };
    let mut answered = try_local_openai_chat(&llm_url, &model, &question(&asks["picture"]));
    let refused_picture = asks["picture"].is_object() && answered.as_ref().is_err_and(NoReply::refuses_the_picture);
    if refused_picture {
        answered = try_local_openai_chat(&llm_url, &model, &question(&Value::Null));
    }
    let reply = match answered {
        Ok(text) => text,
        Err(err) => {
            let err_out = json!({
                "session_id": session_id,
                "ok": false,
                "is_error": true,
                "error": "E_LOCAL_LLM_UNREACHABLE",
                "message": format!("Local LLM endpoint unavailable: {}", err.message),
                "why": err.why,
                "status": err.status,
                "model": model,
                "refused_picture": refused_picture,
                "history_path": history_path.to_string_lossy(),
            });
            println!("{err_out}");
            std::process::exit(1);
        }
    };

    if let Some(ref rec) = user_rec {
        if let Err(err) = append_record(&history_path, rec) {
            eprintln!("xdive-local-session: failed to persist user turn: {err}");
            std::process::exit(1);
        }
    }
    let assistant_rec = json!({
        "role": "assistant",
        "content": reply,
        "to": to,
        "ts_ms": now_epoch_ms() as u64,
    });
    if let Err(err) = append_record(&history_path, &assistant_rec) {
        eprintln!("xdive-local-session: failed to persist assistant turn: {err}");
        std::process::exit(1);
    }

    let turn_count = prior_user_turns.len() + usize::from(!user_text.is_empty());
    let out = json!({
        "session_id": session_id,
        "ok": true,
        "response": reply,
        "turn_count": turn_count,
        "model": model,
        "refused_picture": refused_picture,
        "history_path": history_path.to_string_lossy(),
    });
    println!("{out}");
}
