//! Spoken playback-speed command grammar & open-DATA phrase table (`speech_speed.py` parity).
//!
//! Zero closed enums (Pattern 81): every speak word, faster/slower/reset/join/everyone/group/filler
//! word and reply template comes from DATA (`read-data/speech-speed.json`).

use crate::error::VoiceClientError;
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::Path;
use std::sync::OnceLock;

fn number_with_x_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(\d+(?:\.\d+)?)\s*(?:x|times)\b").unwrap())
}

fn word_token_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\d+(?:\.\d+)?|[a-z]+").unwrap())
}

fn is_number_token(word: &str) -> bool {
    let mut dot_seen = false;
    let mut digits_before = 0usize;
    let mut digits_after = 0usize;
    for ch in word.chars() {
        if ch.is_ascii_digit() {
            if dot_seen {
                digits_after += 1;
            } else {
                digits_before += 1;
            }
        } else if ch == '.' && !dot_seen {
            dot_seen = true;
        } else {
            return false;
        }
    }
    digits_before > 0 && (!dot_seen || digits_after > 0)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NativeSpeedRange {
    pub min: f64,
    pub max: f64,
    #[serde(default)]
    pub duration_ratio: Vec<[f64; 2]>,
}

impl Default for NativeSpeedRange {
    fn default() -> Self {
        Self {
            min: 0.5,
            max: 2.0,
            duration_ratio: vec![
                [0.5, 2.035],
                [0.75, 1.379],
                [1.0, 1.0],
                [1.25, 0.875],
                [1.5, 0.754],
                [2.0, 0.631],
            ],
        }
    }
}

/// Open DATA phrase table loaded from `read-data/speech-speed.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SpeechSpeedData {
    #[serde(default = "default_step")]
    pub step: f64,
    #[serde(default)]
    pub native: NativeSpeedRange,
    pub speak_words: Vec<String>,
    pub faster_words: Vec<String>,
    pub slower_words: Vec<String>,
    #[serde(default)]
    pub up_words: Vec<String>,
    #[serde(default)]
    pub down_words: Vec<String>,
    /// Optional open DATA reset words (e.g. `["normal", "natural", "reset", "default"]`).
    #[serde(default)]
    pub reset_words: Vec<String>,
    pub everyone_words: Vec<String>,
    pub join_words: Vec<String>,
    pub group_word: String,
    pub fillers: Vec<String>,
    #[serde(default)]
    pub legacy_fillers: Vec<String>,
    pub reply_seat: String,
    pub reply_group: String,
    pub reply_everyone: String,
    pub reply_join: String,
}

fn default_step() -> f64 {
    1.25
}

impl SpeechSpeedData {
    pub fn load_from_path(path: &Path) -> Result<Self, VoiceClientError> {
        let raw = fs::read_to_string(path)?;
        let parsed: Self = serde_json::from_str(&raw)?;
        Ok(parsed)
    }
}

/// Parsed spoken speed or group-join command (open `String` `kind` & `action`, Pattern 81).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SpeedCommand {
    /// `"speed"` or `"join"`
    pub kind: String,
    /// `"speech"`, `"speech.group.a.b"`, or `"speech.seat.NAME"`
    pub path: String,
    /// Canonical seat name when targeting a seat
    pub seat: Option<String>,
    /// Group path (`"speech.group...."`) for group target or join destination
    pub group: Option<String>,
    /// `"faster"`, `"slower"`, `"set"`, `"reset"`, or `"join"`
    pub action: String,
    /// Numeric target speed for `"set"` or `"reset"` (`Some(1.0)`)
    pub value: Option<f64>,
}

/// Lower-case words and numbers: `"2.75x"` and `"2.75 times"` both read as `"2.75"`.
pub fn words(text: &str) -> Vec<String> {
    let lower = text.to_ascii_lowercase();
    let spaced = number_with_x_re().replace_all(&lower, " $1 ");
    word_token_re()
        .find_iter(&spaced)
        .map(|m| m.as_str().to_string())
        .collect()
}

fn parse_action(rest: &[String], data: &SpeechSpeedData) -> Option<(String, Option<f64>)> {
    for word in rest {
        if is_number_token(word) {
            if let Ok(num) = word.parse::<f64>() {
                if num.is_finite() && num > 0.0 {
                    return Some(("set".to_string(), Some(num)));
                }
                return None;
            }
        }
    }
    if !data.reset_words.is_empty() && rest.iter().any(|w| data.reset_words.contains(w)) {
        return Some(("reset".to_string(), Some(1.0)));
    }
    let has_faster_direct = rest
        .iter()
        .any(|w| data.faster_words.contains(w) && w != "speed");
    let has_speed_up =
        rest.iter().any(|w| w == "speed") && rest.iter().any(|w| data.up_words.contains(w));
    if has_faster_direct || has_speed_up {
        return Some(("faster".to_string(), None));
    }
    let has_slower_direct = rest.iter().any(|w| data.slower_words.contains(w));
    let has_speed_down =
        rest.iter().any(|w| w == "speed") && rest.iter().any(|w| data.down_words.contains(w));
    if has_slower_direct || has_speed_down {
        return Some(("slower".to_string(), None));
    }
    None
}

fn parse_join(
    ws: &[String],
    data: &SpeechSpeedData,
    by_lower: &HashMap<String, String>,
) -> Option<SpeedCommand> {
    if ws.len() < 4 {
        return None;
    }
    let seat = by_lower.get(&ws[1])?.clone();
    let mut rest = &ws[2..];
    if let Some(first) = rest.first() {
        if matches!(first.as_str(), "in" | "into" | "to") {
            rest = &rest[1..];
        }
    }
    if rest.len() < 2 || rest.last().map(String::as_str) != Some(data.group_word.as_str()) {
        return None;
    }
    let group_parts = &rest[..rest.len() - 1];
    let group = format!("speech.group.{}", group_parts.join("."));
    Some(SpeedCommand {
        kind: "join".to_string(),
        path: format!("speech.seat.{seat}"),
        seat: Some(seat),
        group: Some(group),
        action: "join".to_string(),
        value: None,
    })
}

/// Parse spoken text into a `SpeedCommand`, or `None` when the utterance is not a speed/join command.
pub fn parse(text: &str, seat_names: &[String], data: &SpeechSpeedData) -> Option<SpeedCommand> {
    let mut fillers: HashSet<&str> = data.fillers.iter().map(String::as_str).collect();
    for lf in &data.legacy_fillers {
        fillers.insert(lf.as_str());
    }

    let mut raw_ws = words(text);
    while raw_ws
        .first()
        .is_some_and(|w| fillers.contains(w.as_str()))
    {
        raw_ws.remove(0);
    }
    if raw_ws.is_empty() {
        return None;
    }
    let mut ws = Vec::with_capacity(raw_ws.len());
    ws.push(raw_ws[0].clone());
    for w in raw_ws.into_iter().skip(1) {
        if !fillers.contains(w.as_str()) {
            ws.push(w);
        }
    }
    if ws.is_empty() || ws.len() > 14 {
        return None;
    }

    let mut by_lower: HashMap<String, String> = HashMap::new();
    for name in seat_names {
        by_lower.insert(name.to_ascii_lowercase(), name.clone());
    }

    if data.join_words.contains(&ws[0]) && ws.contains(&data.group_word) {
        return parse_join(&ws, data, &by_lower);
    }

    let speak: HashSet<&str> = data.speak_words.iter().map(String::as_str).collect();
    let mut heads: HashSet<&str> = speak.clone();
    for w in &data.faster_words {
        heads.insert(w.as_str());
    }
    for w in &data.slower_words {
        heads.insert(w.as_str());
    }
    for w in &data.reset_words {
        heads.insert(w.as_str());
    }

    let k = ws.iter().position(|w| heads.contains(w.as_str()))?;
    let target: Vec<&String> = ws[..k]
        .iter()
        .filter(|w| !fillers.contains(w.as_str()))
        .collect();
    let rest = if speak.contains(ws[k].as_str()) {
        &ws[k + 1..]
    } else {
        &ws[k..]
    };

    let (action, value) = parse_action(rest, data)?;
    if target.is_empty() {
        return None;
    }

    if target.len() == 1 && data.everyone_words.contains(target[0]) {
        return Some(SpeedCommand {
            kind: "speed".to_string(),
            path: "speech".to_string(),
            seat: None,
            group: None,
            action,
            value,
        });
    }
    if target.len() >= 2 && target[target.len() - 1] == &data.group_word {
        let parts: Vec<&str> = target[..target.len() - 1]
            .iter()
            .map(|s| s.as_str())
            .collect();
        let group = format!("speech.group.{}", parts.join("."));
        return Some(SpeedCommand {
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
            return Some(SpeedCommand {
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
pub fn command_body(command: &SpeedCommand) -> Value {
    if command.kind == "join" {
        return json!({
            "path": command.path,
            "op": "join",
            "group": command.group,
        });
    }
    if command.action == "set" || command.action == "reset" {
        return json!({
            "path": command.path,
            "op": "set",
            "value": command.value.unwrap_or(1.0),
        });
    }
    json!({
        "path": command.path,
        "op": command.action,
    })
}

/// Format speed value to 3 decimal places, stripping trailing zeros and trailing decimal point.
pub fn format_speed_number(speed: f64) -> String {
    let s = format!("{speed:.3}");
    s.trim_end_matches('0').trim_end_matches('.').to_string()
}

/// Plain-language spoken confirmation rendered from DATA reply templates.
pub fn format_reply(command: &SpeedCommand, data: &SpeechSpeedData, speed: Option<f64>) -> String {
    if command.kind == "join" {
        let seat = command.seat.as_deref().unwrap_or("");
        let group_raw = command.group.as_deref().unwrap_or("");
        let group_short = group_raw.strip_prefix("speech.group.").unwrap_or(group_raw);
        return data
            .reply_join
            .replace("{name}", seat)
            .replace("{group}", group_short);
    }
    let shown = format_speed_number(speed.unwrap_or(1.0));
    if let Some(seat) = &command.seat {
        return data
            .reply_seat
            .replace("{name}", seat)
            .replace("{speed}", &shown);
    }
    if let Some(group_raw) = &command.group {
        let group_pretty = group_raw
            .strip_prefix("speech.group.")
            .unwrap_or(group_raw)
            .replace('.', " ");
        return data
            .reply_group
            .replace("{group}", &group_pretty)
            .replace("{speed}", &shown);
    }
    data.reply_everyone.replace("{speed}", &shown)
}

/// Pattern 12: Guard finite positive speed + optional clamp bounds (V51 allows unbounded when bounds are None).
pub fn clamp_speed(
    speed: f64,
    min_speed: Option<f64>,
    max_speed: Option<f64>,
) -> Result<f64, VoiceClientError> {
    if !speed.is_finite() || speed <= 0.0 {
        return Err(VoiceClientError::InvalidSpeedValue {
            value: speed.to_string(),
            reason: "speed must be a finite number > 0".to_string(),
        });
    }
    let mut out = speed;
    if let Some(lo) = min_speed {
        if !lo.is_finite() || lo <= 0.0 {
            return Err(VoiceClientError::InvalidSpeedValue {
                value: lo.to_string(),
                reason: "min_speed must be finite and > 0".to_string(),
            });
        }
        if out < lo {
            out = lo;
        }
    }
    if let Some(hi) = max_speed {
        if !hi.is_finite() || hi <= 0.0 {
            return Err(VoiceClientError::InvalidSpeedValue {
                value: hi.to_string(),
                reason: "max_speed must be finite and > 0".to_string(),
            });
        }
        if let Some(lo) = min_speed {
            if hi < lo {
                return Err(VoiceClientError::InvalidSpeedValue {
                    value: format!("{lo}..{hi}"),
                    reason: "max_speed must be >= min_speed".to_string(),
                });
            }
        }
        if out > hi {
            out = hi;
        }
    }
    Ok(out)
}

/// Apply a parsed speed action (`faster` / `slower` / `set` / `reset`) to `current_speed`.
pub fn apply_speed_action(
    current_speed: f64,
    action: &str,
    value: Option<f64>,
    step: f64,
    min_bound: Option<f64>,
    max_bound: Option<f64>,
) -> Result<f64, VoiceClientError> {
    let cur = clamp_speed(current_speed, None, None)?;
    if !step.is_finite() || step <= 1.0 {
        return Err(VoiceClientError::InvalidSpeedValue {
            value: step.to_string(),
            reason: "step multiplier must be finite and > 1.0".to_string(),
        });
    }
    let next = match action {
        "faster" => cur * step,
        "slower" => cur / step,
        "reset" => 1.0,
        "set" => value.ok_or_else(|| VoiceClientError::InvalidSpeedValue {
            value: "none".to_string(),
            reason: "set action requires numeric value".to_string(),
        })?,
        other => {
            return Err(VoiceClientError::InvalidSpeedValue {
                value: other.to_string(),
                reason: "unsupported speed action".to_string(),
            });
        }
    };
    clamp_speed(next, min_bound, max_bound)
}

/// Compute `(native_speed, stretch_factor)` from DATA `native` range & measured `duration_ratio` table.
pub fn compute_native_and_stretch(
    target_speed: f64,
    native: &NativeSpeedRange,
) -> Result<(f64, f64), VoiceClientError> {
    let speed = clamp_speed(target_speed, None, None)?;
    if !native.min.is_finite() || native.min <= 0.0 {
        return Err(VoiceClientError::InvalidSpeedValue {
            value: native.min.to_string(),
            reason: "native.min must be finite and > 0".to_string(),
        });
    }
    if !native.max.is_finite() || native.max <= 0.0 {
        return Err(VoiceClientError::InvalidSpeedValue {
            value: native.max.to_string(),
            reason: "native.max must be finite and > 0".to_string(),
        });
    }
    if native.min > native.max {
        return Err(VoiceClientError::InvalidSpeedValue {
            value: format!("{}..{}", native.min, native.max),
            reason: "native.min must be <= native.max".to_string(),
        });
    }
    let native_speed = speed.clamp(native.min, native.max);
    let ratio = interpolate_duration_ratio(native_speed, &native.duration_ratio);
    let stretch = speed * ratio;
    Ok((native_speed, stretch))
}

fn interpolate_duration_ratio(native_speed: f64, table: &[[f64; 2]]) -> f64 {
    if table.is_empty() {
        return 1.0 / native_speed;
    }
    let mut sorted = table.to_vec();
    sorted.sort_by(|a, b| a[0].total_cmp(&b[0]));
    if native_speed <= sorted[0][0] {
        return sorted[0][1];
    }
    let last = sorted[sorted.len() - 1];
    if native_speed >= last[0] {
        return last[1];
    }
    for pair in sorted.windows(2) {
        let (x0, y0) = (pair[0][0], pair[0][1]);
        let (x1, y1) = (pair[1][0], pair[1][1]);
        if native_speed >= x0 && native_speed <= x1 {
            let t = if (x1 - x0).abs() < f64::EPSILON {
                0.0
            } else {
                (native_speed - x0) / (x1 - x0)
            };
            return y0 + t * (y1 - y0);
        }
    }
    1.0 / native_speed
}
