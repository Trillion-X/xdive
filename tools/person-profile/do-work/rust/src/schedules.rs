//! Deterministic IANA-timezone availability schedule evaluator.
//!
//! Full parity with `schedules.py` plus Pattern 106 (Provenance & Precedence) and Pattern 81 (open String states):
//! - Infinite recurrence/context windows (daily, weekdays, weekends, custom days, date ranges,
//!   ISO datetime windows, overnight wrap-around like 22:00-08:00, IANA timezones with DST,
//!   and arbitrary dot-path context predicates).
//! - Open priority ranking (`lock: 400 > dnd: 300 > knock: 200 > open: 100` by default, or any
//!   DATA-supplied priority map / per-rule integer priority).

use crate::config::{AvailabilityPolicy, ProfileConfig};
use crate::error::ProfileError;
use chrono::{DateTime, Datelike, Duration, FixedOffset, NaiveDate, NaiveDateTime, NaiveTime, Timelike, Utc};
use chrono_tz::Tz;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, HashSet};
use std::str::FromStr;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ActiveRuleSummary {
    pub id: String,
    pub label: String,
    pub state: String,
    pub priority: i64,
    pub overlays: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub allow_chimes: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub allow_screen_drops: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub drop_channel: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AvailabilityEvaluation {
    pub state: String,
    pub priority: i64,
    pub active_rules: Vec<ActiveRuleSummary>,
    pub active_overlays: Vec<String>,
    pub allow_chimes: bool,
    pub allow_screen_drops: bool,
    pub default_drop_channel: String,
    pub evaluated_at: String,
    /// Pattern 106: explicit provenance of the winning schedule rule (or `"default"` when no rule matched).
    pub decided_by: String,
}

pub fn default_availability_priority() -> BTreeMap<String, i64> {
    ProfileConfig::default().availability_priority
}

pub fn default_availability_policies() -> BTreeMap<String, AvailabilityPolicy> {
    ProfileConfig::default().availability_policies
}

fn day_to_index(raw: &str) -> Option<u32> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "mon" | "monday" | "0" => Some(0),
        "tue" | "tues" | "tuesday" | "1" => Some(1),
        "wed" | "weds" | "wednesday" | "2" => Some(2),
        "thu" | "thur" | "thurs" | "thursday" | "3" => Some(3),
        "fri" | "friday" | "4" => Some(4),
        "sat" | "saturday" | "5" => Some(5),
        "sun" | "sunday" | "6" => Some(6),
        _ => None,
    }
}

pub fn parse_datetime(raw: Option<&str>) -> Result<DateTime<FixedOffset>, ProfileError> {
    let Some(text) = raw else {
        let now = Utc::now();
        return Ok(now.fixed_offset());
    };
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Err(ProfileError::InvalidDatetime {
            value: text.to_string(),
        });
    }
    if let Ok(dt) = DateTime::parse_from_rfc3339(trimmed) {
        return Ok(dt);
    }
    // Support ISO strings with space separator or missing timezone (assume UTC, matching Python).
    let normalized = trimmed.replace(' ', "T");
    if let Ok(dt) = DateTime::parse_from_rfc3339(&normalized) {
        return Ok(dt);
    }
    // Support offsets without colon like +0000
    if let Ok(dt) = DateTime::parse_from_str(&normalized, "%Y-%m-%dT%H:%M:%S%.f%z") {
        return Ok(dt);
    }
    if let Ok(dt) = DateTime::parse_from_str(&normalized, "%Y-%m-%dT%H:%M%z") {
        return Ok(dt);
    }
    // Naive ISO datetimes -> UTC
    for fmt in [
        "%Y-%m-%dT%H:%M:%S%.f",
        "%Y-%m-%dT%H:%M:%S",
        "%Y-%m-%dT%H:%M",
    ] {
        if let Ok(ndt) = NaiveDateTime::parse_from_str(&normalized, fmt) {
            return Ok(ndt.and_utc().fixed_offset());
        }
    }
    if let Ok(d) = NaiveDate::parse_from_str(trimmed, "%Y-%m-%d") {
        let ndt = d
            .and_hms_opt(0, 0, 0)
            .ok_or_else(|| ProfileError::InvalidDatetime {
                value: text.to_string(),
            })?;
        return Ok(ndt.and_utc().fixed_offset());
    }
    Err(ProfileError::InvalidDatetime {
        value: text.to_string(),
    })
}

pub fn parse_time_of_day(raw: &str) -> Result<NaiveTime, ProfileError> {
    let trimmed = raw.trim();
    let parts: Vec<&str> = trimmed.split(':').collect();
    if parts.len() != 2 && parts.len() != 3 {
        return Err(ProfileError::InvalidTimeOfDay {
            value: raw.to_string(),
        });
    }
    let hour: u32 = parts[0].parse().map_err(|_| ProfileError::InvalidTimeOfDay {
        value: raw.to_string(),
    })?;
    let minute: u32 = parts[1].parse().map_err(|_| ProfileError::InvalidTimeOfDay {
        value: raw.to_string(),
    })?;
    let second: u32 = if parts.len() == 3 {
        parts[2].parse().map_err(|_| ProfileError::InvalidTimeOfDay {
            value: raw.to_string(),
        })?
    } else {
        0
    };
    if hour == 24 && minute == 0 && second == 0 {
        return NaiveTime::from_hms_micro_opt(23, 59, 59, 999_999).ok_or_else(|| {
            ProfileError::InvalidTimeOfDay {
                value: raw.to_string(),
            }
        });
    }
    NaiveTime::from_hms_opt(hour, minute, second).ok_or_else(|| ProfileError::InvalidTimeOfDay {
        value: raw.to_string(),
    })
}

pub fn parse_date(raw: &str) -> Result<NaiveDate, ProfileError> {
    let trimmed = raw.trim();
    let prefix: String = trimmed.chars().take(10).collect();
    NaiveDate::parse_from_str(&prefix, "%Y-%m-%d").map_err(|_| ProfileError::InvalidDate {
        value: raw.to_string(),
    })
}

fn normalize_days(days: &Value) -> Result<HashSet<u32>, ProfileError> {
    let mut out = HashSet::new();
    let Some(arr) = days.as_array() else {
        return Ok(out);
    };
    for item in arr {
        if let Some(n) = item.as_i64() {
            if (0..=6).contains(&n) {
                out.insert(n as u32);
                continue;
            }
            return Err(ProfileError::InvalidWeekday {
                value: n.to_string(),
            });
        }
        let s = match item.as_str() {
            Some(s) => s.to_string(),
            None => item.to_string(),
        };
        if let Some(idx) = day_to_index(&s) {
            out.insert(idx);
        } else {
            return Err(ProfileError::InvalidWeekday { value: s });
        }
    }
    Ok(out)
}

fn day_matches_recurrence(
    check_date: NaiveDate,
    rule: &Map<String, Value>,
) -> Result<bool, ProfileError> {
    let weekday = check_date.weekday().num_days_from_monday();

    if let Some(custom_days) = rule.get("days") {
        if !custom_days.is_null() {
            let allowed = normalize_days(custom_days)?;
            if allowed.is_empty() || !allowed.contains(&weekday) {
                return Ok(false);
            }
        }
    }

    let Some(recurrence) = rule.get("recurrence") else {
        return Ok(true);
    };
    if recurrence.is_null() {
        return Ok(true);
    }
    if let Some(rec_str) = recurrence.as_str() {
        let rec = rec_str.trim().to_ascii_lowercase();
        if rec.is_empty()
            || matches!(
                rec.as_str(),
                "always" | "daily" | "custom" | "once" | "date_range"
            )
        {
            return Ok(true);
        }
        if rec == "weekdays" {
            return Ok(weekday < 5);
        }
        if rec == "weekends" {
            return Ok(weekday >= 5);
        }
        if let Some(idx) = day_to_index(&rec) {
            return Ok(weekday == idx);
        }
        // Open recurrence string (e.g. custom calendar tag): allow if no day filter failed
        return Ok(true);
    }
    if recurrence.is_array() {
        let allowed = normalize_days(recurrence)?;
        return Ok(allowed.contains(&weekday));
    }
    Ok(true)
}

fn lookup_context_value<'a>(context: &'a Map<String, Value>, key: &str) -> (bool, Option<&'a Value>) {
    if let Some(v) = context.get(key) {
        return (true, Some(v));
    }
    if key.contains('.') {
        let mut cur: Option<&Value> = None;
        for (idx, part) in key.split('.').enumerate() {
            if idx == 0 {
                match context.get(part) {
                    Some(v) => cur = Some(v),
                    None => return (false, None),
                }
            } else {
                match cur.and_then(|v| v.as_object()).and_then(|m| m.get(part)) {
                    Some(v) => cur = Some(v),
                    None => return (false, None),
                }
            }
        }
        return (cur.is_some(), cur);
    }
    (false, None)
}

fn json_values_equal(a: &Value, b: &Value) -> bool {
    if a == b {
        return true;
    }
    // Numeric equivalence (e.g. JSON 1 == 1.0), excluding bools.
    if let (Some(fa), Some(fb)) = (a.as_f64(), b.as_f64()) {
        if fa.is_finite() && fb.is_finite() {
            return fa == fb;
        }
    }
    false
}

fn predicate_matches(actual_exists: bool, actual: Option<&Value>, expected: &Value) -> bool {
    if let Some(ops) = expected.as_object() {
        for (op, target) in ops {
            match op.as_str() {
                "exists" => {
                    let want = target.as_bool().unwrap_or(false);
                    if actual_exists != want {
                        return false;
                    }
                }
                _ if !actual_exists => return false,
                "eq" => {
                    if !actual.is_some_and(|a| json_values_equal(a, target)) {
                        return false;
                    }
                }
                "ne" => {
                    if actual.is_some_and(|a| json_values_equal(a, target)) {
                        return false;
                    }
                }
                "in" => {
                    let Some(arr) = target.as_array() else {
                        return false;
                    };
                    if !actual.is_some_and(|a| arr.iter().any(|x| json_values_equal(a, x))) {
                        return false;
                    }
                }
                "not_in" => {
                    if let Some(arr) = target.as_array() {
                        if actual.is_some_and(|a| arr.iter().any(|x| json_values_equal(a, x))) {
                            return false;
                        }
                    }
                }
                "gt" => {
                    let (Some(a), Some(t)) = (actual.and_then(Value::as_f64), target.as_f64()) else {
                        return false;
                    };
                    if !(a.is_finite() && t.is_finite() && a > t) {
                        return false;
                    }
                }
                "gte" => {
                    let (Some(a), Some(t)) = (actual.and_then(Value::as_f64), target.as_f64()) else {
                        return false;
                    };
                    if !(a.is_finite() && t.is_finite() && a >= t) {
                        return false;
                    }
                }
                "lt" => {
                    let (Some(a), Some(t)) = (actual.and_then(Value::as_f64), target.as_f64()) else {
                        return false;
                    };
                    if !(a.is_finite() && t.is_finite() && a < t) {
                        return false;
                    }
                }
                "lte" => {
                    let (Some(a), Some(t)) = (actual.and_then(Value::as_f64), target.as_f64()) else {
                        return false;
                    };
                    if !(a.is_finite() && t.is_finite() && a <= t) {
                        return false;
                    }
                }
                "contains" => match actual {
                    Some(Value::String(s)) => {
                        let needle = match target.as_str() {
                            Some(t) => t.to_string(),
                            None => target.to_string(),
                        };
                        if !s.contains(&needle) {
                            return false;
                        }
                    }
                    Some(Value::Array(arr)) => {
                        if !arr.iter().any(|x| json_values_equal(x, target)) {
                            return false;
                        }
                    }
                    _ => return false,
                },
                _ => return false,
            }
        }
        return true;
    }
    actual_exists && actual.is_some_and(|a| json_values_equal(a, expected))
}

fn context_matches(rule: &Map<String, Value>, context: &Map<String, Value>) -> bool {
    let Some(when) = rule.get("when") else {
        return true;
    };
    if when.is_null() {
        return true;
    }
    let Some(when_obj) = when.as_object() else {
        return false;
    };
    for (k, expected) in when_obj {
        let (exists, actual) = lookup_context_value(context, k);
        if !predicate_matches(exists, actual, expected) {
            return false;
        }
    }
    true
}

fn localize_date_time(
    now_dt: DateTime<FixedOffset>,
    rule: &Map<String, Value>,
    context: &Map<String, Value>,
) -> Result<(NaiveDate, NaiveTime), ProfileError> {
    let tz_raw = rule
        .get("timezone")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            context
                .get("timezone")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
        });

    if let Some(tz_name) = tz_raw {
        let trimmed = tz_name.trim();
        let tz = Tz::from_str(trimmed).map_err(|_| ProfileError::UnknownTimezone {
            timezone: trimmed.to_string(),
        })?;
        let local = now_dt.with_timezone(&tz);
        let t = NaiveTime::from_hms_micro_opt(
            local.hour(),
            local.minute(),
            local.second(),
            local.nanosecond() / 1_000,
        )
        .unwrap_or_else(|| local.time());
        return Ok((local.date_naive(), t));
    }

    let t = NaiveTime::from_hms_micro_opt(
        now_dt.hour(),
        now_dt.minute(),
        now_dt.second(),
        now_dt.nanosecond() / 1_000,
    )
    .unwrap_or_else(|| now_dt.time());
    Ok((now_dt.date_naive(), t))
}

fn date_bounds_match(
    check_date: NaiveDate,
    rule: &Map<String, Value>,
) -> Result<bool, ProfileError> {
    if let Some(sd) = rule.get("start_date").filter(|v| !v.is_null()) {
        let raw = sd.as_str().ok_or_else(|| ProfileError::InvalidDate {
            value: sd.to_string(),
        })?;
        if check_date < parse_date(raw)? {
            return Ok(false);
        }
    }
    if let Some(ed) = rule.get("end_date").filter(|v| !v.is_null()) {
        let raw = ed.as_str().ok_or_else(|| ProfileError::InvalidDate {
            value: ed.to_string(),
        })?;
        if check_date > parse_date(raw)? {
            return Ok(false);
        }
    }
    Ok(true)
}

fn datetime_bounds_match(
    now_dt: DateTime<FixedOffset>,
    rule: &Map<String, Value>,
) -> Result<bool, ProfileError> {
    if let Some(sa) = rule.get("start_at").filter(|v| !v.is_null()) {
        let raw = sa.as_str().ok_or_else(|| ProfileError::InvalidDatetime {
            value: sa.to_string(),
        })?;
        if now_dt < parse_datetime(Some(raw))? {
            return Ok(false);
        }
    }
    if let Some(ea) = rule.get("end_at").filter(|v| !v.is_null()) {
        let raw = ea.as_str().ok_or_else(|| ProfileError::InvalidDatetime {
            value: ea.to_string(),
        })?;
        if now_dt >= parse_datetime(Some(raw))? {
            return Ok(false);
        }
    }
    Ok(true)
}

fn rule_matches(
    rule: &Map<String, Value>,
    now_dt: DateTime<FixedOffset>,
    context: &Map<String, Value>,
) -> Result<bool, ProfileError> {
    if rule.get("enabled").and_then(Value::as_bool) == Some(false) {
        return Ok(false);
    }
    if !context_matches(rule, context) {
        return Ok(false);
    }
    if !datetime_bounds_match(now_dt, rule)? {
        return Ok(false);
    }

    let (local_date, cur_t) = localize_date_time(now_dt, rule, context)?;
    let start_raw = rule.get("start").filter(|v| !v.is_null());
    let end_raw = rule.get("end").filter(|v| !v.is_null());

    if let (Some(sr), Some(er)) = (start_raw, end_raw) {
        let start_str = sr.as_str().ok_or_else(|| ProfileError::InvalidTimeOfDay {
            value: sr.to_string(),
        })?;
        let end_str = er.as_str().ok_or_else(|| ProfileError::InvalidTimeOfDay {
            value: er.to_string(),
        })?;
        let start_t = parse_time_of_day(start_str)?;
        let end_t = parse_time_of_day(end_str)?;

        if start_t <= end_t {
            // Same-day window [start, end)
            if !(cur_t >= start_t && cur_t < end_t) {
                return Ok(false);
            }
            return Ok(date_bounds_match(local_date, rule)?
                && day_matches_recurrence(local_date, rule)?);
        } else {
            // Overnight wrap-around window (e.g. 22:00 -> 08:00)
            if cur_t >= start_t {
                return Ok(date_bounds_match(local_date, rule)?
                    && day_matches_recurrence(local_date, rule)?);
            }
            if cur_t < end_t {
                let prev_date = local_date - Duration::days(1);
                return Ok(date_bounds_match(prev_date, rule)?
                    && day_matches_recurrence(prev_date, rule)?);
            }
            return Ok(false);
        }
    }

    Ok(date_bounds_match(local_date, rule)? && day_matches_recurrence(local_date, rule)?)
}

fn extract_rule_overlays(rule: &Map<String, Value>) -> Vec<String> {
    let mut out = Vec::new();
    if let Some(auto_ov) = rule.get("auto_overlay").and_then(Value::as_str) {
        let trimmed = auto_ov.trim();
        if !trimmed.is_empty() {
            out.push(trimmed.to_string());
        }
    }
    if let Some(overlays) = rule.get("overlays").and_then(Value::as_array) {
        for item in overlays {
            if let Some(s) = item.as_str() {
                let trimmed = s.trim();
                if !trimmed.is_empty() {
                    out.push(trimmed.to_string());
                }
            }
        }
    }
    out
}

/// Evaluate open availability schedules deterministically at `now_dt` + `context`.
pub fn evaluate_availability(
    schedules: &[Value],
    now_dt: Option<&str>,
    context: Option<&Map<String, Value>>,
    default_state: &str,
    priority_order: Option<&BTreeMap<String, i64>>,
    state_policies: Option<&BTreeMap<String, AvailabilityPolicy>>,
) -> Result<AvailabilityEvaluation, ProfileError> {
    let dt = parse_datetime(now_dt)?;
    let empty_ctx = Map::new();
    let ctx = context.unwrap_or(&empty_ctx);

    let mut priorities = default_availability_priority();
    if let Some(po) = priority_order {
        for (k, v) in po {
            priorities.insert(k.clone(), *v);
        }
    }

    let mut policies = default_availability_policies();
    if let Some(sp) = state_policies {
        for (k, v) in sp {
            policies.insert(k.clone(), v.clone());
        }
    }

    let mut matched: Vec<(i64, i64, isize, ActiveRuleSummary)> = Vec::new();
    for (idx, raw_val) in schedules.iter().enumerate() {
        let Some(raw_rule) = raw_val.as_object() else {
            continue;
        };
        if !rule_matches(raw_rule, dt, ctx)? {
            continue;
        }
        let state = raw_rule
            .get("state")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("dnd")
            .to_string();
        let state_rank = *priorities.get(&state).unwrap_or(&150);
        let effective_priority = raw_rule
            .get("priority")
            .and_then(|v| v.as_i64().or_else(|| v.as_f64().map(|f| f as i64)))
            .unwrap_or(state_rank);
        let id = raw_rule
            .get("id")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format!("rule-{idx}"));
        let label = raw_rule
            .get("label")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| id.clone());
        let overlays = extract_rule_overlays(raw_rule);
        let allow_chimes = raw_rule.get("allow_chimes").and_then(Value::as_bool);
        let allow_screen_drops = raw_rule.get("allow_screen_drops").and_then(Value::as_bool);
        let drop_channel = raw_rule
            .get("drop_channel")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_string);

        matched.push((
            effective_priority,
            state_rank,
            -(idx as isize),
            ActiveRuleSummary {
                id,
                label,
                state,
                priority: effective_priority,
                overlays,
                allow_chimes,
                allow_screen_drops,
                drop_channel,
            },
        ));
    }

    let evaluated_at = dt.to_rfc3339();

    if matched.is_empty() {
        let fallback_open = AvailabilityPolicy {
            allow_chimes: true,
            allow_screen_drops: true,
            default_drop_channel: "screen_layer".to_string(),
        };
        let base_policy = policies.get(default_state).unwrap_or(&fallback_open);
        return Ok(AvailabilityEvaluation {
            state: default_state.to_string(),
            priority: *priorities.get(default_state).unwrap_or(&100),
            active_rules: Vec::new(),
            active_overlays: Vec::new(),
            allow_chimes: base_policy.allow_chimes,
            allow_screen_drops: base_policy.allow_screen_drops,
            default_drop_channel: base_policy.default_drop_channel.clone(),
            evaluated_at,
            decided_by: "default".to_string(),
        });
    }

    // Highest priority first; winning rule is matched[0].
    matched.sort_by(|a, b| (b.0, b.1, b.2).cmp(&(a.0, a.1, a.2)));
    let active_rules: Vec<ActiveRuleSummary> = matched.iter().map(|m| m.3.clone()).collect();
    let winner = &active_rules[0];
    let winning_state = winner.state.clone();
    let default_restricted = AvailabilityPolicy {
        allow_chimes: false,
        allow_screen_drops: false,
        default_drop_channel: "inbox".to_string(),
    };
    let winning_policy = policies.get(&winning_state).unwrap_or(&default_restricted);

    let allow_chimes = winner.allow_chimes.unwrap_or(winning_policy.allow_chimes);
    let allow_screen_drops = winner
        .allow_screen_drops
        .unwrap_or(winning_policy.allow_screen_drops);
    let default_drop_channel = winner
        .drop_channel
        .clone()
        .unwrap_or_else(|| winning_policy.default_drop_channel.clone());

    // Overlays ordered lowest-priority -> highest-priority so higher-priority overlays override lower ones cleanly.
    let mut ordered_overlays: Vec<String> = Vec::new();
    for item in matched.iter().rev() {
        for ov in &item.3.overlays {
            if let Some(pos) = ordered_overlays.iter().position(|x| x == ov) {
                ordered_overlays.remove(pos);
            }
            ordered_overlays.push(ov.clone());
        }
    }

    Ok(AvailabilityEvaluation {
        state: winning_state,
        priority: winner.priority,
        decided_by: winner.id.clone(),
        active_rules,
        active_overlays: ordered_overlays,
        allow_chimes,
        allow_screen_drops,
        default_drop_channel,
        evaluated_at,
    })
}
