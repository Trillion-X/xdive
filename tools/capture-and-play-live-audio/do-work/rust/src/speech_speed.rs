//! Speaking speed by spoken command: DATA-driven grammar, request body, and reply builder.
//!
//! Full Rust port of `speech_speed.py` + `voice-local-server/do-work/speech_speed.py`.

use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::OnceLock;

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct SpeechSpeedData {
    pub step: f64,
    pub speak_words: Vec<String>,
    pub faster_words: Vec<String>,
    pub slower_words: Vec<String>,
    pub up_words: Vec<String>,
    pub down_words: Vec<String>,
    pub everyone_words: Vec<String>,
    pub join_words: Vec<String>,
    pub group_word: String,
    pub fillers: Vec<String>,
    pub legacy_fillers: Vec<String>,
    pub reply_seat: String,
    pub reply_group: String,
    pub reply_everyone: String,
    pub reply_join: String,
}

impl Default for SpeechSpeedData {
    fn default() -> Self {
        let vec_s = |items: &[&str]| items.iter().map(|s| (*s).to_string()).collect();
        Self {
            step: 1.25,
            speak_words: vec_s(&["speak", "speaking", "talk", "talking", "say", "saying"]),
            faster_words: vec_s(&["faster", "quicker", "quickly", "speed"]),
            slower_words: vec_s(&["slower", "slow", "slowly"]),
            up_words: vec_s(&["up"]),
            down_words: vec_s(&["down"]),
            everyone_words: vec_s(&["everyone", "everybody", "all"]),
            join_words: vec_s(&["put", "move"]),
            group_word: "group".to_string(),
            fillers: vec_s(&[
                "hey", "ok", "okay", "please", "xdive", "now", "can", "could", "would", "you",
                "just", "tell", "ask", "the", "to", "and",
            ]),
            legacy_fillers: vec_s(&["freefall"]),
            reply_seat: "{name} now speaks at {speed} times natural speed.".to_string(),
            reply_group: "The {group} group now speaks at {speed} times natural speed.".to_string(),
            reply_everyone: "Everyone now speaks at {speed} times natural speed.".to_string(),
            reply_join: "{name} is now in the {group} group.".to_string(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SpeechSpeedCommand {
    pub kind: String, // "speed" | "join"
    pub path: String, // "speech", "speech.group.A.B", or "speech.seat.NAME"
    pub seat: Option<String>,
    pub group: Option<String>,
    pub action: String, // "faster" | "slower" | "set" | "join"
    pub value: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SpeechSpeedReply {
    pub text: String,
    pub voice: Option<String>,
    pub command: SpeechSpeedCommand,
}

fn num_with_x_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(\d+(?:\.\d+)?)\s*(?:x|times)\b").unwrap())
}

fn token_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\d+(?:\.\d+)?|[a-z]+").unwrap())
}

/// Lower-case words and numbers: `"2.75x"` and `"2.75 times"` both read as `"2.75"`.
pub fn words(text: &str) -> Vec<String> {
    let low = text.to_lowercase();
    let spaced = num_with_x_re().replace_all(&low, " $1 ");
    token_re()
        .find_iter(&spaced)
        .map(|m| m.as_str().to_string())
        .collect()
}

fn is_number(word: &str) -> bool {
    !word.is_empty()
        && word.bytes().all(|b| b.is_ascii_digit() || b == b'.')
        && word.parse::<f64>().is_ok()
}

fn parse_action(rest: &[String], data: &SpeechSpeedData) -> Option<(String, Option<f64>)> {
    for w in rest {
        if is_number(w) {
            let v: f64 = w.parse().ok()?;
            return if v > 0.0 {
                Some(("set".to_string(), Some(v)))
            } else {
                None
            };
        }
    }
    let has_faster = rest
        .iter()
        .any(|w| w != "speed" && data.faster_words.iter().any(|f| f == w));
    let has_speed_up = rest.iter().any(|w| w == "speed")
        && rest
            .iter()
            .any(|w| data.up_words.iter().any(|u| u == w));
    if has_faster || has_speed_up {
        return Some(("faster".to_string(), None));
    }
    if rest
        .iter()
        .any(|w| data.slower_words.iter().any(|s| s == w))
    {
        return Some(("slower".to_string(), None));
    }
    None
}

fn parse_join(
    ws: &[String],
    data: &SpeechSpeedData,
    by_lower: &HashMap<String, String>,
) -> Option<SpeechSpeedCommand> {
    if ws.len() < 4 {
        return None;
    }
    let seat = by_lower.get(&ws[1])?.clone();
    let mut rest = &ws[2..];
    if let Some(first) = rest.first() {
        if first == "in" || first == "into" || first == "to" {
            rest = &rest[1..];
        }
    }
    if rest.len() < 2 || rest.last().map(String::as_str) != Some(data.group_word.as_str()) {
        return None;
    }
    let group = format!("speech.group.{}", rest[..rest.len() - 1].join("."));
    Some(SpeechSpeedCommand {
        kind: "join".to_string(),
        path: format!("speech.seat.{seat}"),
        seat: Some(seat),
        group: Some(group),
        action: "join".to_string(),
        value: None,
    })
}

/// Parse a spoken speed or group-join command, or return `None` when not a speed command.
pub fn parse(
    text: &str,
    seat_names: &[String],
    data: &SpeechSpeedData,
) -> Option<SpeechSpeedCommand> {
    let mut fillers: HashSet<&str> = data.fillers.iter().map(String::as_str).collect();
    for lf in &data.legacy_fillers {
        fillers.insert(lf.as_str());
    }

    let mut ws = words(text);
    while !ws.is_empty() && fillers.contains(ws[0].as_str()) {
        ws.remove(0);
    }
    if ws.is_empty() {
        return None;
    }
    let first = ws[0].clone();
    let mut filtered = vec![first];
    for w in ws.into_iter().skip(1) {
        if !fillers.contains(w.as_str()) {
            filtered.push(w);
        }
    }
    if filtered.is_empty() || filtered.len() > 14 {
        return None;
    }

    let by_lower: HashMap<String, String> = seat_names
        .iter()
        .map(|n| (n.to_lowercase(), n.clone()))
        .collect();

    if data.join_words.iter().any(|j| j == &filtered[0])
        && filtered.iter().any(|w| w == &data.group_word)
    {
        return parse_join(&filtered, data, &by_lower);
    }

    let speak: HashSet<&str> = data.speak_words.iter().map(String::as_str).collect();
    let mut heads: HashSet<&str> = speak.clone();
    for w in &data.faster_words {
        heads.insert(w.as_str());
    }
    for w in &data.slower_words {
        heads.insert(w.as_str());
    }

    let k = filtered.iter().position(|w| heads.contains(w.as_str()))?;
    let target: Vec<&String> = filtered[..k]
        .iter()
        .filter(|w| !fillers.contains(w.as_str()))
        .collect();
    let rest = if speak.contains(filtered[k].as_str()) {
        &filtered[k + 1..]
    } else {
        &filtered[k..]
    };
    let (action, value) = parse_action(rest, data)?;
    if target.is_empty() {
        return None;
    }

    if target.len() == 1 && data.everyone_words.iter().any(|e| e == target[0]) {
        return Some(SpeechSpeedCommand {
            kind: "speed".to_string(),
            path: "speech".to_string(),
            seat: None,
            group: None,
            action,
            value,
        });
    }
    if target.len() >= 2 && target[target.len() - 1] == &data.group_word {
        let gparts: Vec<&str> = target[..target.len() - 1]
            .iter()
            .map(|s| s.as_str())
            .collect();
        let group = format!("speech.group.{}", gparts.join("."));
        return Some(SpeechSpeedCommand {
            kind: "speed".to_string(),
            path: group.clone(),
            seat: None,
            group: Some(group),
            action,
            value,
        });
    }
    if target.len() == 1 {
        if let Some(seat) = by_lower.get(target[0]) {
            return Some(SpeechSpeedCommand {
                kind: "speed".to_string(),
                path: format!("speech.seat.{seat}"),
                seat: Some(seat.clone()),
                group: None,
                action,
                value,
            });
        }
    }
    None
}

/// Request JSON body for `POST /v1/audio/speed/set`.
pub fn body(cmd: &SpeechSpeedCommand) -> Value {
    if cmd.kind == "join" {
        json!({ "path": cmd.path, "op": "join", "group": cmd.group })
    } else if cmd.action == "set" {
        json!({ "path": cmd.path, "op": "set", "value": cmd.value })
    } else {
        json!({ "path": cmd.path, "op": cmd.action })
    }
}

/// Plain-word reply rendered from DATA templates.
pub fn reply(cmd: &SpeechSpeedCommand, data: &SpeechSpeedData, speed: Option<f64>) -> String {
    if cmd.kind == "join" {
        let g = cmd
            .group
            .as_deref()
            .and_then(|s| s.strip_prefix("speech.group."))
            .unwrap_or("");
        return data
            .reply_join
            .replace("{name}", cmd.seat.as_deref().unwrap_or(""))
            .replace("{group}", g);
    }
    let shown = speed
        .map(|s| {
            let formatted = format!("{s:.3}");
            formatted
                .trim_end_matches('0')
                .trim_end_matches('.')
                .to_string()
        })
        .unwrap_or_else(|| "1".to_string());
    if let Some(ref seat) = cmd.seat {
        return data
            .reply_seat
            .replace("{name}", seat)
            .replace("{speed}", &shown);
    }
    if let Some(ref group) = cmd.group {
        let g = group
            .strip_prefix("speech.group.")
            .unwrap_or(group)
            .replace('.', " ");
        return data
            .reply_group
            .replace("{group}", &g)
            .replace("{speed}", &shown);
    }
    data.reply_everyone.replace("{speed}", &shown)
}

/// Load seat names from a JSON file (`{"names": [{"name": "..."}]}`).
pub fn load_seat_names(path: impl AsRef<Path>) -> Vec<String> {
    let Ok(raw) = std::fs::read_to_string(path) else {
        return Vec::new();
    };
    let Ok(val) = serde_json::from_str::<Value>(&raw) else {
        return Vec::new();
    };
    val.get("names")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|r| r.get("name").and_then(|n| n.as_str()).map(String::from))
                .collect()
        })
        .unwrap_or_default()
}

/// Look up a seat's configured voice from a seats JSON map.
pub fn load_seat_voice(path: impl AsRef<Path>, name: &str) -> Option<String> {
    let raw = std::fs::read_to_string(path).ok()?;
    let val: Value = serde_json::from_str(&raw).ok()?;
    for (_, seat) in val.as_object()? {
        if seat.get("name").and_then(|v| v.as_str()) == Some(name) {
            return seat.get("voice").and_then(|v| v.as_str()).map(String::from);
        }
    }
    None
}

/// Handle a heard speech-speed command end-to-end: parse the utterance, POST `body(cmd)` to
/// `{base_url}/v1/audio/speed/set` over loopback HTTP, and return the rendered `SpeechSpeedReply`
/// (`Ok(None)` when `text` is not a speed command).
pub fn heard(
    text: &str,
    base_url: &str,
    seat_names: &[String],
    seats_path: Option<&Path>,
    data: &SpeechSpeedData,
    timeout_s: f64,
) -> Result<Option<SpeechSpeedReply>, crate::error::LiveAudioError> {
    let Some(cmd) = parse(text, seat_names, data) else {
        return Ok(None);
    };
    let verified_base = crate::stt::loopback_url(base_url)?;
    let url = format!("{verified_base}/v1/audio/speed/set");
    let payload = serde_json::to_vec(&body(&cmd)).map_err(|e| {
        crate::error::LiveAudioError::InvalidJson {
            message: e.to_string(),
        }
    })?;
    let timeout = crate::stt::safe_timeout_duration(timeout_s);
    let (status, resp_bytes) = crate::stt::StdHttpTransport.request(
        "POST",
        &url,
        &[],
        Some("application/json"),
        &payload,
        timeout,
    )?;
    if status >= 400 || status == 0 {
        let preview = String::from_utf8_lossy(&resp_bytes[..resp_bytes.len().min(200)]).into_owned();
        return Err(crate::error::LiveAudioError::Http {
            status,
            message: preview,
        });
    }
    let parsed: Value = serde_json::from_slice(&resp_bytes).unwrap_or_else(|_| json!({}));
    let speed = parsed.get("speed").and_then(|v| v.as_f64()).or(cmd.value);
    let voice = cmd
        .seat
        .as_deref()
        .and_then(|seat| seats_path.and_then(|p| load_seat_voice(p, seat)));
    Ok(Some(SpeechSpeedReply {
        text: reply(&cmd, data, speed),
        voice,
        command: cmd,
    }))
}
