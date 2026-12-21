//! Zero-model Q&A over newest recorded step + V44 live-cursor glide (`room_ask.py` parity).

use chrono::{DateTime, Local};
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::sync::OnceLock;

fn why_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?i)\b(why|reason|because)\b").unwrap())
}

pub fn format_clock(at: &str) -> String {
    match DateTime::parse_from_rfc3339(at) {
        Ok(dt) => dt.with_timezone(&Local).format("%I:%M:%S %p %Z").to_string(),
        Err(_) => at.to_string(),
    }
}

fn non_empty_str(v: Option<&Value>) -> Option<String> {
    v.and_then(|val| match val {
        Value::String(s) => {
            let t = s.trim();
            if t.is_empty() {
                None
            } else {
                Some(t.to_string())
            }
        }
        Value::Null => None,
        other => {
            let s = other.to_string();
            let t = s.trim();
            if t.is_empty() {
                None
            } else {
                Some(t.to_string())
            }
        }
    })
}

fn extract_point_pair(v: Option<&Value>) -> Option<[f64; 2]> {
    let arr = v?.as_array()?;
    if arr.len() < 2 {
        return None;
    }
    let x = arr[0].as_f64()?;
    let y = arr[1].as_f64()?;
    if x.is_finite() && y.is_finite() {
        Some([x, y])
    } else {
        None
    }
}

fn find_matching_step<'a>(rows: &'a [Value], step_id: Option<&str>) -> Option<&'a Value> {
    let wanted = step_id?.trim();
    if wanted.is_empty() || rows.is_empty() {
        return None;
    }
    for row in rows.iter().rev() {
        let Some(obj) = row.as_object() else {
            continue;
        };
        for key in ["step_id", "id", "at"] {
            if let Some(val) = obj.get(key) {
                if !val.is_null() {
                    let s = match val.as_str() {
                        Some(st) => st.trim().to_string(),
                        None => val.to_string(),
                    };
                    if s == wanted {
                        return Some(row);
                    }
                }
            }
        }
    }
    None
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AskAnswer {
    pub text: String,
    pub point: Option<[f64; 2]>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub step_at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub item_id: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub step_id: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// Answer a spoken question about the newest recorded step or a pinned item without calling any LLM.
pub fn answer(question: &str, rows: &[Value], item: Option<&Value>) -> AskAnswer {
    if let Some(item_obj) = item.and_then(Value::as_object) {
        let item_data = item_obj.get("data").and_then(Value::as_object);
        let item_step_id = item_obj
            .get("step_id")
            .filter(|v| !v.is_null())
            .or_else(|| item_data.and_then(|d| d.get("step_id")).filter(|v| !v.is_null()));
        let item_step_id_str = item_step_id.and_then(|v| v.as_str().map(str::to_string));
        let matched = find_matching_step(rows, item_step_id_str.as_deref());

        let raw_reason = item_obj
            .get("reason")
            .filter(|v| non_empty_str(Some(v)).is_some())
            .or_else(|| {
                item_data
                    .and_then(|d| d.get("reason"))
                    .filter(|v| non_empty_str(Some(v)).is_some())
            })
            .or_else(|| {
                matched
                    .and_then(|m| m.get("reason"))
                    .filter(|v| non_empty_str(Some(v)).is_some())
            });
        let reason = non_empty_str(raw_reason).unwrap_or_default();

        if !reason.is_empty() || matched.is_some() {
            let label = non_empty_str(item_obj.get("title"))
                .or_else(|| non_empty_str(item_obj.get("kind")))
                .or_else(|| non_empty_str(item_obj.get("id")))
                .unwrap_or_else(|| "this item".to_string());
            let step_at = matched
                .and_then(|m| non_empty_str(m.get("at")))
                .or_else(|| non_empty_str(item_obj.get("created_at")))
                .or_else(|| non_empty_str(item_obj.get("updated_at")));
            let when = step_at.as_deref().map(format_clock);

            let base = if let Some(m) = matched {
                let outcome = m.get("outcome").and_then(Value::as_str).unwrap_or("");
                let step = m.get("step").and_then(Value::as_str).unwrap_or("");
                let when_s = when.as_deref().unwrap_or("");
                if outcome == "refused" {
                    let err = m.get("error").and_then(Value::as_str).unwrap_or("");
                    format!("At {when_s} I tried {step} for {label}. It was refused: {err}.")
                } else {
                    format!("At {when_s} I placed {label} during {step}.")
                }
            } else if let Some(when_s) = &when {
                let maker = non_empty_str(item_obj.get("made_by")).unwrap_or_else(|| "I".into());
                format!("At {when_s} {maker} placed {label}.")
            } else {
                let maker = non_empty_str(item_obj.get("made_by")).unwrap_or_else(|| "I".into());
                format!("{maker} placed {label}.")
            };

            let text = if !reason.is_empty() {
                format!("{base} Why: {}.", reason.trim_end_matches('.'))
            } else {
                format!("{base} No reason was written with that step.")
            };

            let point = matched
                .and_then(|m| extract_point_pair(m.get("point")))
                .or_else(|| {
                    let x = item_obj.get("x").and_then(Value::as_f64)?;
                    let y = item_obj.get("y").and_then(Value::as_f64)?;
                    if x.is_finite() && y.is_finite() {
                        Some([x, y])
                    } else {
                        None
                    }
                });

            return AskAnswer {
                text,
                point,
                step_at,
                item_id: item_obj.get("id").cloned(),
                step_id: item_step_id.cloned(),
                reason: if reason.is_empty() { None } else { Some(reason) },
            };
        }
    }

    if rows.is_empty() {
        if let Some(item_obj) = item.and_then(Value::as_object) {
            let point = match (
                item_obj.get("x").and_then(Value::as_f64),
                item_obj.get("y").and_then(Value::as_f64),
            ) {
                (Some(x), Some(y)) if x.is_finite() && y.is_finite() => Some([x, y]),
                _ => None,
            };
            return AskAnswer {
                text: "No reason was written for this item yet, and no step has run yet today."
                    .to_string(),
                point,
                step_at: None,
                item_id: item_obj.get("id").cloned(),
                step_id: item_obj.get("step_id").cloned(),
                reason: None,
            };
        }
        return AskAnswer {
            text: "No step has run yet today, so there is no step to tell you about.".to_string(),
            point: None,
            step_at: None,
            item_id: None,
            step_id: None,
            reason: None,
        };
    }

    let last = &rows[rows.len() - 1];
    let last_at = last.get("at").and_then(Value::as_str).unwrap_or("");
    let when = format_clock(last_at);
    let step = last.get("step").and_then(Value::as_str).unwrap_or("");
    let outcome = last.get("outcome").and_then(Value::as_str).unwrap_or("");
    let mut text = if outcome == "refused" {
        let err = last.get("error").and_then(Value::as_str).unwrap_or("");
        format!("At {when} I tried {step}. It was refused: {err}.")
    } else {
        format!("At {when} I ran {step}.")
    };

    let last_reason = non_empty_str(last.get("reason"));
    if why_regex().is_match(question) {
        if let Some(r) = &last_reason {
            text.push_str(&format!(" Why: {}.", r.trim_end_matches('.')));
        } else {
            text.push_str(" No reason was written with that step.");
        }
    }

    let point = extract_point_pair(last.get("point"));
    let item_obj = item.and_then(Value::as_object);
    AskAnswer {
        text,
        point,
        step_at: Some(last_at.to_string()),
        item_id: item_obj.and_then(|m| m.get("id").cloned()),
        step_id: item_obj.and_then(|m| m.get("step_id").cloned()),
        reason: if item_obj.is_some() { last_reason } else { None },
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LiveCursorAnswer {
    #[serde(flatten)]
    pub answer: AskAnswer,
    pub agent: String,
    pub cursor_moved: bool,
}

/// V44: Answer a spoken question to the agent cursor and glide the cursor onto the step's point.
pub fn ask_live_cursor<F>(
    question: &str,
    rows: &[Value],
    cursor_move: Option<F>,
    agent: Option<&str>,
    item: Option<&Value>,
) -> LiveCursorAnswer
where
    F: FnOnce(&str, f64, f64, &str),
{
    let ans = answer(question, rows, item);
    let last_agent = agent
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .or_else(|| {
            rows.last()
                .and_then(|r| r.get("agent"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
        })
        .unwrap_or_else(|| "assistant".to_string());

    let mut cursor_moved = false;
    if let (Some(move_fn), Some([x, y])) = (cursor_move, ans.point) {
        let preview: String = ans.text.chars().take(80).collect();
        move_fn(&last_agent, x, y, &preview);
        cursor_moved = true;
    }

    LiveCursorAnswer {
        answer: ans,
        agent: last_agent,
        cursor_moved,
    }
}
