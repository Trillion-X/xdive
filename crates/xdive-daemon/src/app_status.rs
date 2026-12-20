//! Native arm64 Rust engine for `xdive.app` readiness & permission diagnostics (`src/xdive/app_status.py`).
//!
//! Reads `~/Library/Application Support/xdive/readiness.json`, validates schema v1, formats
//! human-readable elapsed age strings, and computes doctor report lines and fixes.

use serde_json::{json, Value};
use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

pub const STATUS_FILE: &str = "Library/Application Support/xdive/readiness.json";
pub const SETTINGS: &str = "System Settings > Privacy & Security";
pub const DEFAULT_APP_PLACES: &[&str] = &["/Applications/xdive.app", "Applications/xdive.app"];

fn default_home_dir() -> PathBuf {
    env::var("HOME")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
}

fn now_epoch_secs() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

pub fn status_path(home: Option<&Path>) -> PathBuf {
    home.map(PathBuf::from)
        .unwrap_or_else(default_home_dir)
        .join(STATUS_FILE)
}

pub fn installed_app(home: Option<&Path>, app_places: Option<&[String]>) -> Option<PathBuf> {
    let home_dir = home.map(PathBuf::from).unwrap_or_else(default_home_dir);
    let places: Vec<String> = match app_places {
        Some(p) => p.to_vec(),
        None => DEFAULT_APP_PLACES.iter().map(|s| (*s).to_string()).collect(),
    };
    for place in places {
        let p = PathBuf::from(&place);
        let resolved = if p.is_absolute() { p } else { home_dir.join(p) };
        if resolved.is_dir() {
            return Some(resolved);
        }
    }
    None
}

pub fn read_status(path: &Path) -> Option<Value> {
    let raw = fs::read_to_string(path).ok()?;
    let data: Value = serde_json::from_str(&raw).ok()?;
    let obj = data.as_object()?;
    if obj.get("version").and_then(|v| v.as_i64()) != Some(1) {
        return None;
    }
    if !obj.get("checked_at").map(|v| v.is_string()).unwrap_or(false) {
        return None;
    }
    if !obj.get("screen_recording").map(|v| v.is_boolean()).unwrap_or(false) {
        return None;
    }
    if !obj.get("accessibility").map(|v| v.is_boolean()).unwrap_or(false) {
        return None;
    }
    if !obj.get("microphone").map(|v| v.is_string()).unwrap_or(false) {
        return None;
    }
    Some(data)
}

/// Howard Hinnant's days-from-civil algorithm (UTC epoch 1970-01-01 = 0).
fn days_from_civil(year: i64, month: u32, day: u32) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = (y - era * 400) as u64;
    let m = month as u64;
    let d = day as u64;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146097 + (doe as i64) - 719468
}

/// Parse an ISO-8601 / RFC-3339 timestamp (`YYYY-MM-DDTHH:MM:SS(.frac)?(Z|[+-]HH:MM)`).
pub fn parse_iso_timestamp(input: &str) -> Option<f64> {
    let s = input.trim();
    if s.len() < 19 {
        return None;
    }
    let bytes = s.as_bytes();
    if bytes[4] != b'-' || bytes[7] != b'-' || (bytes[10] != b'T' && bytes[10] != b't' && bytes[10] != b' ')
        || bytes[13] != b':' || bytes[16] != b':'
    {
        return None;
    }
    let year: i64 = s[0..4].parse().ok()?;
    let month: u32 = s[5..7].parse().ok()?;
    let day: u32 = s[8..10].parse().ok()?;
    let hour: u32 = s[11..13].parse().ok()?;
    let min: u32 = s[14..16].parse().ok()?;
    let sec: u32 = s[17..19].parse().ok()?;
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) || hour > 23 || min > 59 || sec > 60 {
        return None;
    }

    let mut rest = &s[19..];
    let mut frac = 0.0f64;
    if let Some(after_dot) = rest.strip_prefix('.') {
        let digits_len = after_dot
            .bytes()
            .take_while(|b| b.is_ascii_digit())
            .count();
        if digits_len == 0 {
            return None;
        }
        let frac_str = format!("0.{}", &after_dot[..digits_len]);
        frac = frac_str.parse::<f64>().ok()?;
        rest = &after_dot[digits_len..];
    }

    let tz_offset_secs: i64 = if rest == "Z" || rest == "z" || rest.is_empty() {
        0
    } else if (rest.starts_with('+') || rest.starts_with('-')) && rest.len() == 6 && rest.as_bytes()[3] == b':' {
        let sign: i64 = if rest.starts_with('+') { 1 } else { -1 };
        let th: i64 = rest[1..3].parse().ok()?;
        let tm: i64 = rest[4..6].parse().ok()?;
        if th > 23 || tm > 59 {
            return None;
        }
        sign * (th * 3600 + tm * 60)
    } else {
        return None;
    };

    let days = days_from_civil(year, month, day);
    let secs = days * 86400 + (hour as i64) * 3600 + (min as i64) * 60 + (sec as i64) - tz_offset_secs;
    Some((secs as f64) + frac)
}

pub fn format_age(checked_at: &str, now: f64) -> String {
    let Some(then) = parse_iso_timestamp(checked_at) else {
        return "at an unknown time".to_string();
    };
    let diff = now - then;
    let s = if diff <= 0.0 { 0i64 } else { diff as i64 };
    if s < 90 {
        return "just now".to_string();
    }
    if s < 90 * 60 {
        let mins = ((s as f64) / 60.0).round_ties_even() as i64;
        return format!("{mins} min ago");
    }
    if s < 36 * 3600 {
        let hrs = ((s as f64) / 3600.0).round_ties_even() as i64;
        return format!("{hrs} h ago");
    }
    let days = ((s as f64) / 86400.0).round_ties_even() as i64;
    format!("{days} days ago")
}

fn mic_words(raw: &str) -> &str {
    match raw {
        "allowed" => "ok",
        "not-asked" => "not asked yet (asked when you first hold the talk key)",
        "denied" => "DENIED",
        "restricted" => "restricted",
        other => other,
    }
}

pub fn report(
    status: Option<&Value>,
    app: Option<&str>,
    now: Option<f64>,
) -> (Vec<String>, Vec<String>) {
    let now_s = now.unwrap_or_else(now_epoch_secs);
    let Some(st_obj) = status.and_then(|v| v.as_object()) else {
        return match app.filter(|s| !s.is_empty()) {
            None => (
                vec!["xdive.app: not found in /Applications or ~/Applications (CLI only).".to_string()],
                Vec::new(),
            ),
            Some(app_path) => (
                vec![format!("xdive.app at {app_path}: no check recorded yet.")],
                vec![
                    "Open xdive.app once (open -a xdive) so it records its own permissions, then run xdive doctor again. The permissions listed at the top belong to this terminal, not to xdive.app.".to_string(),
                ],
            ),
        };
    };

    let where_str = st_obj
        .get("app_path")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .or_else(|| app.filter(|s| !s.is_empty()))
        .unwrap_or("xdive.app");
    let checked_at = st_obj
        .get("checked_at")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let screen_rec = st_obj
        .get("screen_recording")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let accessibility = st_obj
        .get("accessibility")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let microphone = st_obj
        .get("microphone")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let talk_problem = st_obj
        .get("talk_shortcut_problem")
        .and_then(|v| match v {
            Value::Null | Value::Bool(false) => None,
            Value::String(s) if s.is_empty() => None,
            Value::String(s) => Some(s.clone()),
            other => Some(other.to_string()),
        });

    let mut lines = vec![
        format!(
            "xdive.app's own permissions (recorded by the app {}, {}):",
            format_age(checked_at, now_s),
            where_str
        ),
        format!("  {:<17} {}", "Screen Recording", if screen_rec { "ok" } else { "MISSING" }),
        format!("  {:<17} {}", "Accessibility", if accessibility { "ok" } else { "MISSING" }),
        format!("  {:<17} {}", "Microphone", mic_words(microphone)),
        format!(
            "  {:<17} {}",
            "Talk shortcut",
            match &talk_problem {
                None => "ok".to_string(),
                Some(t) => format!("NOT WORKING: {t}"),
            }
        ),
    ];

    let mut fixes = Vec::new();
    let tail = "turn on xdive (not this terminal), then quit and reopen xdive.";
    if !screen_rec {
        fixes.push(format!(
            "xdive.app cannot see the screen: Screen Recording is off for xdive. Open {SETTINGS} > Screen & System Audio Recording, {tail}"
        ));
    }
    if !accessibility {
        fixes.push(format!(
            "xdive.app cannot read or use other apps, so no screen is sent and nothing is clicked or typed: Accessibility is off for xdive. Open {SETTINGS} > Accessibility (on macOS 27.3 and later: System & App Protection Override), {tail} Already on? Remove xdive with - and add this copy with +."
        ));
    }
    if microphone == "denied" {
        fixes.push(format!(
            "xdive.app cannot hear you: the microphone is off for xdive. Open {SETTINGS} > Microphone and turn on xdive, or type your request instead."
        ));
    }
    if let Some(t) = talk_problem {
        fixes.push(format!(
            "xdive.app's talk shortcut does not work: {t} Pick another in xdive > Settings > Shortcuts."
        ));
    }
    let _ = &mut lines;
    (lines, fixes)
}

pub fn check(
    home: Option<&Path>,
    app_places: Option<&[String]>,
    now: Option<f64>,
) -> Value {
    let app = installed_app(home, app_places);
    let status = read_status(&status_path(home));
    let app_str = app.as_ref().map(|p| p.to_string_lossy().into_owned());
    let (lines, fixes) = report(status.as_ref(), app_str.as_deref(), now);
    let has_app = app.is_some() || status.is_some();
    json!({
        "ok": true,
        "lines": lines,
        "fixes": fixes,
        "has_app": has_app,
        "app_path": app_str,
        "status": status,
    })
}

// ------------------------------------------------------------------ JSON Dispatch Entry

pub fn dispatch_app_status_op(op: &str, req: &Value) -> Option<Value> {
    let home = req
        .get("home")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(PathBuf::from);
    let app_places: Option<Vec<String>> = req
        .get("app_places")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(String::from))
                .collect()
        });

    match op {
        "app_status_installed_app" => {
            let found = installed_app(home.as_deref(), app_places.as_deref())
                .map(|p| p.to_string_lossy().into_owned());
            Some(json!({ "ok": true, "app_path": found }))
        }
        "app_status_read" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            let st = if path.is_empty() {
                None
            } else {
                read_status(Path::new(path))
            };
            Some(json!({ "ok": true, "status": st }))
        }
        "app_status_age" => {
            let checked_at = req.get("checked_at").and_then(|v| v.as_str()).unwrap_or("");
            let now = req.get("now").and_then(|v| v.as_f64()).unwrap_or_else(now_epoch_secs);
            Some(json!({ "ok": true, "age": format_age(checked_at, now) }))
        }
        "app_status_report" => {
            let status = req.get("status").filter(|v| !v.is_null());
            let app = req.get("app").and_then(|v| v.as_str());
            let now = req.get("now").and_then(|v| v.as_f64());
            let (lines, fixes) = report(status, app, now);
            Some(json!({ "ok": true, "lines": lines, "fixes": fixes }))
        }
        "app_status_check" => {
            let now = req.get("now").and_then(|v| v.as_f64());
            Some(check(home.as_deref(), app_places.as_deref(), now))
        }
        _ => None,
    }
}

// ------------------------------------------------------------------ Unit Tests

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: f64 = 1_800_000_000.0; // 2027-01-15T08:00:00Z

    fn sample_status() -> Value {
        json!({
            "version": 1,
            "checked_at": "2027-01-15T07:57:00Z",
            "app_path": "/Applications/xdive.app",
            "screen_recording": true,
            "accessibility": true,
            "microphone": "allowed",
        })
    }

    #[test]
    fn age_words_match_python_parity() {
        assert_eq!(format_age("2027-01-15T08:00:00Z", NOW + 30.0), "just now");
        assert_eq!(format_age("2027-01-15T07:57:00Z", NOW), "3 min ago");
        assert_eq!(format_age("2027-01-15T08:00:00Z", NOW + 3.0 * 3600.0), "3 h ago");
        assert_eq!(format_age("2027-01-15T08:00:00Z", NOW + 3.0 * 86400.0), "3 days ago");
        assert_eq!(format_age("not-a-timestamp", NOW), "at an unknown time");
    }

    #[test]
    fn report_and_fixes_match_exact_wording() {
        let (lines, fixes) = report(Some(&sample_status()), None, Some(NOW));
        assert!(fixes.is_empty());
        assert!(lines[0].contains("recorded by the app 3 min ago, /Applications/xdive.app"));

        let mut bad = sample_status();
        bad["screen_recording"] = json!(false);
        bad["accessibility"] = json!(false);
        bad["microphone"] = json!("denied");
        let (bad_lines, bad_fixes) = report(Some(&bad), None, Some(NOW));
        assert_eq!(bad_fixes.len(), 3);
        assert!(bad_lines.join("\n").contains("MISSING"));
        assert!(bad_lines.join("\n").contains("DENIED"));

        let (cli_lines, cli_fixes) = report(None, None, Some(NOW));
        assert!(cli_fixes.is_empty());
        assert!(cli_lines[0].contains("CLI only"));
    }

    #[test]
    fn read_status_rejects_foreign_or_invalid_files() {
        let dir = env::temp_dir().join(format!("xdive-appstatus-test-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let p = dir.join("readiness.json");

        fs::write(&p, "not json").unwrap();
        assert!(read_status(&p).is_none());

        fs::write(&p, r#"{"version": 2, "checked_at": "2027-01-15T08:00:00Z", "screen_recording": true, "accessibility": true, "microphone": "allowed"}"#).unwrap();
        assert!(read_status(&p).is_none());

        fs::write(&p, serde_json::to_string(&sample_status()).unwrap()).unwrap();
        assert!(read_status(&p).is_some());

        let _ = fs::remove_dir_all(&dir);
    }
}
