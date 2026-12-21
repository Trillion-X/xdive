//! Native arm64 Rust Wake Seeds & Direct Vault+PSQL Fallback Engine (`xdive-daemon`).
//!
//! Single authority for:
//! - Seed citation term extraction (`terms_of`), subject matching (`subject_rows`),
//!   and America/Chicago DST-aware timestamp formatting (`format_chicago_cst`)
//! - Primary `read-seeds.py` subprocess execution with augmented GUI `PATH` & deadline
//! - Direct vault-reader (`read-a-held-value.sh`) -> `with-the-held-password.py` -> `psql`
//!   piped fallback with guaranteed temp-file cleanup and child kill-on-timeout
//! - Wake subprocess error formatting (`format_proc_exit_error`, `format_proc_timeout_error`)

use crate::wake::{
    build_seeds_reader_argv, extract_seeds_block, format_brief_block, format_short_error,
    resolve_direct_seeds_config, search_path,
};

const DEFAULT_BRIEF_TEXT_LIMIT: usize = 300;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::env;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::thread;
use std::time::{Duration, Instant};

static TMP_SQL_SEQ: AtomicU64 = AtomicU64::new(1);

const DIRECT_SEEDS_SQL: &str = concat!(
    "SELECT COALESCE(json_agg(row_to_json(q)), '[]'::json) FROM (",
    "SELECT id, words, his_words, ",
    "to_char(at AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"') AS at, came_from ",
    "FROM public.seeds ",
    "WHERE EXISTS (SELECT 1 FROM jsonb_array_elements_text(:'terms_json'::jsonb) AS t(term) ",
    "WHERE words ILIKE '%' || t.term || '%' OR his_words ILIKE '%' || t.term || '%') ",
    "ORDER BY at DESC LIMIT :lim",
    ") q;\n",
);

const STOP_WORDS: &[&str] = &[
    "about", "after", "again", "against", "also", "back", "because", "been", "before", "being",
    "below", "between", "both", "could", "does", "doing", "down", "during", "each", "from",
    "have", "having", "here", "into", "just", "like", "made", "make", "more", "most", "much",
    "must", "never", "only", "other", "over", "same", "should", "some", "such", "than", "that",
    "their", "them", "then", "there", "these", "they", "this", "those", "through", "today",
    "under", "until", "very", "want", "wants", "what", "when", "where", "which", "while", "will",
    "with", "would", "your", "yours", "know", "going", "think", "still", "really", "thing",
    "things", "it's", "don't", "that's",
];

// ------------------------------------------------------------------ Seed Citation Rules

fn is_term_rest_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'_' | b'\'' | b'-')
}

/// Extract content terms (words of 4+ chars starting with ASCII alpha, excluding stop words).
pub fn terms_of(words: &str, limit: usize) -> Vec<String> {
    let bytes = words.as_bytes();
    let mut seen: Vec<String> = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i].is_ascii_alphabetic() {
            let start = i;
            i += 1;
            while i < bytes.len() && is_term_rest_byte(bytes[i]) {
                i += 1;
            }
            if i - start >= 4 {
                let term = words[start..i].to_ascii_lowercase();
                if !STOP_WORDS.contains(&term.as_str()) && !seen.iter().any(|s| s == &term) {
                    seen.push(term);
                    if seen.len() == limit {
                        break;
                    }
                }
            }
        } else {
            i += 1;
        }
    }
    seen
}

pub fn subject_terms(subject: &str) -> Vec<String> {
    subject
        .split('|')
        .map(|part| part.trim().to_lowercase())
        .filter(|part| !part.is_empty())
        .collect()
}

fn days_from_civil(year: i64, month: u32, day: u32) -> i64 {
    let y = year - if month <= 2 { 1 } else { 0 };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = (y - era * 400) as u64;
    let m = month as u64;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + (day as u64) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + (doe as i64) - 719_468
}

fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = (if mp < 10 { mp + 3 } else { mp - 9 }) as u32;
    let year = y + if m <= 2 { 1 } else { 0 };
    (year, m, d)
}

/// Day of week for civil date: 0 = Sunday, 1 = Monday, ..., 6 = Saturday.
fn day_of_week(year: i64, month: u32, day: u32) -> u32 {
    // 1970-01-01 was Thursday (4).
    let d = days_from_civil(year, month, day);
    (d + 4).rem_euclid(7) as u32
}

/// US Central Time (America/Chicago) UTC offset in seconds for a UTC epoch second.
/// DST starts 2nd Sunday of March at 02:00 CST (08:00 UTC) and ends 1st Sunday of November at 02:00 CDT (07:00 UTC).
fn chicago_utc_offset_secs(utc_secs: i64) -> i64 {
    let days = utc_secs.div_euclid(86_400);
    let (year, _, _) = civil_from_days(days);
    let mar1_dow = day_of_week(year, 3, 1);
    let first_sun_mar = 1 + (7 - mar1_dow) % 7;
    let second_sun_mar = first_sun_mar + 7;
    let dst_start_utc = days_from_civil(year, 3, second_sun_mar) * 86_400 + 8 * 3600;

    let nov1_dow = day_of_week(year, 11, 1);
    let first_sun_nov = 1 + (7 - nov1_dow) % 7;
    let dst_end_utc = days_from_civil(year, 11, first_sun_nov) * 86_400 + 7 * 3600;

    if utc_secs >= dst_start_utc && utc_secs < dst_end_utc {
        -5 * 3600
    } else {
        -6 * 3600
    }
}

/// Parse an ISO-8601 timestamp with timezone into UTC microseconds since Unix epoch.
pub fn parse_iso_to_epoch_us(raw: &str) -> Option<i64> {
    let s = raw.trim();
    if s.len() < 20 {
        return None;
    }
    let bytes = s.as_bytes();
    if bytes[4] != b'-' || bytes[7] != b'-' || !matches!(bytes[10], b'T' | b't' | b' ') {
        return None;
    }
    let year: i64 = s[0..4].parse().ok()?;
    let month: u32 = s[5..7].parse().ok()?;
    let day: u32 = s[8..10].parse().ok()?;
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    let rest = &s[11..];
    if rest.len() < 8 {
        return None;
    }
    let rb = rest.as_bytes();
    if rb[2] != b':' || rb[5] != b':' {
        return None;
    }
    let hour: i64 = rest[0..2].parse().ok()?;
    let min: i64 = rest[3..5].parse().ok()?;
    let sec: i64 = rest[6..8].parse().ok()?;
    let mut tail = &rest[8..];

    let mut micros: i64 = 0;
    if let Some(after_dot) = tail.strip_prefix('.') {
        let digits_end = after_dot
            .bytes()
            .position(|b| !b.is_ascii_digit())
            .unwrap_or(after_dot.len());
        let frac = &after_dot[..digits_end];
        if !frac.is_empty() {
            let mut padded = String::with_capacity(6);
            for ch in frac.chars().take(6) {
                padded.push(ch);
            }
            while padded.len() < 6 {
                padded.push('0');
            }
            micros = padded.parse().ok()?;
        }
        tail = &after_dot[digits_end..];
    }

    let tz_offset_secs: i64 = if tail == "Z" || tail == "z" {
        0
    } else if tail.len() >= 6 && (tail.starts_with('+') || tail.starts_with('-')) {
        let sign: i64 = if tail.starts_with('-') { -1 } else { 1 };
        let tzb = tail.as_bytes();
        if tzb[3] != b':' {
            return None;
        }
        let tzh: i64 = tail[1..3].parse().ok()?;
        let tzm: i64 = tail[4..6].parse().ok()?;
        sign * (tzh * 3600 + tzm * 60)
    } else if tail.len() == 5 && (tail.starts_with('+') || tail.starts_with('-')) {
        let sign: i64 = if tail.starts_with('-') { -1 } else { 1 };
        let tzh: i64 = tail[1..3].parse().ok()?;
        let tzm: i64 = tail[3..5].parse().ok()?;
        sign * (tzh * 3600 + tzm * 60)
    } else {
        return None;
    };

    let days = days_from_civil(year, month, day);
    let secs = days * 86_400 + hour * 3600 + min * 60 + sec - tz_offset_secs;
    Some(secs * 1_000_000 + micros)
}

/// Format a timezone-aware ISO seed timestamp in America/Chicago matching Python's `seed_citations.cst_text`.
pub fn format_chicago_cst(raw: &str) -> Option<String> {
    let epoch_us = parse_iso_to_epoch_us(raw)?;
    let utc_secs = epoch_us.div_euclid(1_000_000);
    let local_secs = utc_secs + chicago_utc_offset_secs(utc_secs);
    let local_days = local_secs.div_euclid(86_400);
    let sec_of_day = local_secs.rem_euclid(86_400);
    let (year, month, day) = civil_from_days(local_days);
    let hour24 = (sec_of_day / 3600) as u32;
    let minute = ((sec_of_day % 3600) / 60) as u32;
    let ampm = if hour24 < 12 { "AM" } else { "PM" };
    let hour12 = match hour24 % 12 {
        0 => 12,
        h => h,
    };
    const MONTHS: [&str; 12] = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ];
    let mon = MONTHS.get((month as usize).saturating_sub(1)).copied().unwrap_or("Jan");
    Some(format!("{hour12:02}:{minute:02} {ampm} CST {mon} {day:02} {year:04}"))
}

/// Filter rows matching any subject term (case-insensitive) in `words` or `his_words`, newest first.
pub fn subject_rows(rows: &[Value], subject: &str) -> Vec<Value> {
    let needles = subject_terms(subject);
    if needles.is_empty() {
        return Vec::new();
    }
    let mut hits: Vec<(i64, Value)> = Vec::new();
    for row in rows {
        let Some(obj) = row.as_object() else {
            continue;
        };
        let words_lc = obj
            .get("words")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_lowercase();
        let his_lc = obj
            .get("his_words")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_lowercase();
        if needles
            .iter()
            .any(|needle| words_lc.contains(needle.as_str()) || his_lc.contains(needle.as_str()))
        {
            let ts = obj
                .get("at")
                .and_then(|v| v.as_str())
                .and_then(parse_iso_to_epoch_us)
                .unwrap_or(i64::MIN);
            hits.push((ts, row.clone()));
        }
    }
    hits.sort_by(|a, b| b.0.cmp(&a.0));
    hits.into_iter().map(|(_, v)| v).collect()
}

// ------------------------------------------------------------------ Subprocess Utilities

fn find_executable_in_path(cmd: &str, path_env: &str) -> Option<PathBuf> {
    if cmd.is_empty() {
        return None;
    }
    if cmd.contains('/') {
        let p = PathBuf::from(cmd);
        return if is_executable_file(&p) { Some(p) } else { None };
    }
    for dir in env::split_paths(path_env) {
        if dir.as_os_str().is_empty() {
            continue;
        }
        let cand = dir.join(cmd);
        if is_executable_file(&cand) {
            return Some(cand);
        }
    }
    None
}

fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = fs::metadata(path) else {
        return false;
    };
    if !meta.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

fn resolve_tool_path(rel: &str, tools_roots: &[PathBuf], project_root: Option<&Path>) -> PathBuf {
    let rel_tool = rel.strip_prefix("tools/").unwrap_or(rel);
    for root in tools_roots {
        let cand = root.join(rel_tool);
        if cand.exists() {
            return cand;
        }
    }
    if let Some(pr) = project_root {
        return pr.join(rel);
    }
    PathBuf::from(rel)
}

enum WaitOutcome {
    Exited {
        code: i32,
        stdout: String,
        stderr: String,
    },
    TimedOut,
}

fn wait_child_with_timeout(mut child: Child, timeout_s: f64) -> Result<WaitOutcome, String> {
    let stdout_pipe = child.stdout.take();
    let stderr_pipe = child.stderr.take();

    let out_handle = thread::spawn(move || {
        let mut buf = Vec::new();
        if let Some(mut p) = stdout_pipe {
            let _ = p.read_to_end(&mut buf);
        }
        String::from_utf8_lossy(&buf).into_owned()
    });
    let err_handle = thread::spawn(move || {
        let mut buf = Vec::new();
        if let Some(mut p) = stderr_pipe {
            let _ = p.read_to_end(&mut buf);
        }
        String::from_utf8_lossy(&buf).into_owned()
    });

    let deadline = Instant::now() + Duration::from_secs_f64(timeout_s.max(0.1));
    let exit_code: Option<i32> = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Some(status.code().unwrap_or(1)),
            Ok(None) => {
                if Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    break None;
                }
                thread::sleep(Duration::from_millis(5));
            }
            Err(e) => {
                let _ = child.kill();
                let _ = child.wait();
                let _ = out_handle.join();
                let _ = err_handle.join();
                return Err(format!("wait failed: {e}"));
            }
        }
    };

    let stdout = out_handle.join().unwrap_or_default();
    let stderr = err_handle.join().unwrap_or_default();
    match exit_code {
        Some(code) => Ok(WaitOutcome::Exited {
            code,
            stdout,
            stderr,
        }),
        None => Ok(WaitOutcome::TimedOut),
    }
}

struct TempFileGuard(PathBuf);

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

// ------------------------------------------------------------------ Direct Vault + PSQL Fallback

#[allow(clippy::too_many_arguments)]
pub fn read_seeds_direct(
    text: &str,
    seeds: &Value,
    sub_env: &HashMap<String, String>,
    py_exe: &str,
    tools_roots: &[PathBuf],
    project_root: Option<&Path>,
    limit: Option<usize>,
    text_limit: usize,
    include_read_instruction: bool,
) -> Option<String> {
    let cfg_val = resolve_direct_seeds_config(seeds, limit);
    let cfg = cfg_val.as_object()?;
    let database = cfg.get("database").and_then(|v| v.as_str()).unwrap_or("");
    let connection_secret = cfg
        .get("connection_secret")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let vault_reader = PathBuf::from(cfg.get("vault_reader").and_then(|v| v.as_str()).unwrap_or(""));
    let password_wrapper = PathBuf::from(
        cfg.get("password_wrapper")
            .and_then(|v| v.as_str())
            .unwrap_or(""),
    );
    let citations_rel = cfg
        .get("citations_rel")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let timeout_s = cfg
        .get("timeout_s")
        .and_then(|v| v.as_f64())
        .unwrap_or(15.0);
    let effective_limit = cfg
        .get("effective_limit")
        .and_then(|v| v.as_u64())
        .unwrap_or(5) as usize;

    let path_env = sub_env
        .get("PATH")
        .map(String::as_str)
        .unwrap_or("");
    let psql_bin = find_executable_in_path("psql", path_env)?;
    if py_exe.is_empty() || database.is_empty() || !vault_reader.is_file() || !password_wrapper.is_file() {
        return None;
    }
    let citations_path = resolve_tool_path(citations_rel, tools_roots, project_root);
    if !citations_path.is_file() {
        return None;
    }

    let terms = terms_of(text, 8);
    if terms.is_empty() {
        return Some(format_brief_block(&[], text_limit, include_read_instruction));
    }

    let seq = TMP_SQL_SEQ.fetch_add(1, Ordering::Relaxed);
    let sql_path = env::temp_dir().join(format!(
        "xdive-seeds-{}-{seq}.sql",
        std::process::id()
    ));
    if fs::write(&sql_path, DIRECT_SEEDS_SQL).is_err() {
        return None;
    }
    let _guard = TempFileGuard(sql_path.clone());

    let mut vault_cmd = Command::new("/bin/sh");
    vault_cmd
        .arg(&vault_reader)
        .arg("read")
        .arg(connection_secret)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .env_clear()
        .envs(sub_env);

    let mut vault_child = vault_cmd.spawn().ok()?;
    let vault_stdout = match vault_child.stdout.take() {
        Some(s) => s,
        None => {
            let _ = vault_child.kill();
            let _ = vault_child.wait();
            return None;
        }
    };
    let vault_stderr = vault_child.stderr.take();
    let vault_err_thread = thread::spawn(move || {
        let mut buf = Vec::new();
        if let Some(mut p) = vault_stderr {
            let _ = p.read_to_end(&mut buf);
        }
    });

    let terms_json = serde_json::to_string(&terms).ok()?;
    let mut psql_cmd = Command::new(py_exe);
    psql_cmd
        .arg("-I")
        .arg(&password_wrapper)
        .arg(&psql_bin)
        .arg(format!("service={database}"))
        .arg("-X")
        .arg("-v")
        .arg("ON_ERROR_STOP=1")
        .arg("-t")
        .arg("-A")
        .arg("-v")
        .arg(format!("terms_json={terms_json}"))
        .arg("-v")
        .arg(format!("lim={effective_limit}"))
        .arg("-f")
        .arg(&sql_path)
        .stdin(Stdio::from(vault_stdout))
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .env_clear()
        .envs(sub_env);

    let psql_child = match psql_cmd.spawn() {
        Ok(c) => c,
        Err(_) => {
            let _ = vault_child.kill();
            let _ = vault_child.wait();
            let _ = vault_err_thread.join();
            return None;
        }
    };

    let psql_outcome = wait_child_with_timeout(psql_child, timeout_s);

    // Wait briefly for vault child to finish cleanly (or kill if stuck)
    let vault_deadline = Instant::now() + Duration::from_secs(5);
    let vault_code = loop {
        match vault_child.try_wait() {
            Ok(Some(st)) => break st.code().unwrap_or(1),
            Ok(None) => {
                if Instant::now() >= vault_deadline {
                    let _ = vault_child.kill();
                    let _ = vault_child.wait();
                    break 1;
                }
                thread::sleep(Duration::from_millis(5));
            }
            Err(_) => {
                let _ = vault_child.kill();
                let _ = vault_child.wait();
                break 1;
            }
        }
    };
    let _ = vault_err_thread.join();

    let (psql_code, psql_stdout) = match psql_outcome {
        Ok(WaitOutcome::Exited { code, stdout, .. }) => (code, stdout),
        _ => return None,
    };
    if vault_code != 0 || psql_code != 0 {
        return None;
    }

    let trimmed = psql_stdout.trim();
    let parsed: Value = serde_json::from_str(if trimmed.is_empty() { "[]" } else { trimmed }).ok()?;
    let mut rows = parsed.as_array()?.clone();
    for row in &mut rows {
        if let Some(obj) = row.as_object_mut() {
            if let Some(cf_str) = obj.get("came_from").and_then(|v| v.as_str()).map(String::from) {
                if let Ok(cf_val) = serde_json::from_str::<Value>(&cf_str) {
                    obj.insert("came_from".to_string(), cf_val);
                } else {
                    return None;
                }
            }
        }
    }

    let filtered = subject_rows(&rows, &terms.join("|"));
    let mut prepared: Vec<Value> = Vec::with_capacity(filtered.len());
    for mut row in filtered {
        let at_str = row
            .get("at")
            .and_then(|v| v.as_str())
            .map(String::from)
            .unwrap_or_default();
        let cst_at = format_chicago_cst(&at_str)?;
        if let Some(obj) = row.as_object_mut() {
            obj.insert("cst_at".to_string(), Value::String(cst_at));
        }
        prepared.push(row);
    }

    Some(format_brief_block(&prepared, text_limit, include_read_instruction))
}

// ------------------------------------------------------------------ Primary Seeds Block Engine

#[allow(clippy::too_many_arguments)]
pub fn run_seeds_block(
    text: &str,
    rules: &Value,
    custom_reader: Option<&str>,
    py_exe: &str,
    path_env: Option<&str>,
    tools_roots: &[PathBuf],
    project_root: Option<&Path>,
    limit: Option<usize>,
    text_limit: usize,
    include_read_instruction: bool,
) -> Result<String, String> {
    let seeds = rules
        .get("seeds")
        .ok_or_else(|| "missing seeds config in rules".to_string())?;
    let plan = build_seeds_reader_argv(
        seeds,
        custom_reader,
        py_exe,
        tools_roots,
        project_root,
        text,
        limit,
    )?;
    let effective_limit = plan
        .get("effective_limit")
        .and_then(|v| v.as_u64())
        .unwrap_or(5) as usize;
    let timeout_s = plan
        .get("timeout_s")
        .and_then(|v| v.as_f64())
        .unwrap_or(120.0);
    let argv: Vec<String> = plan
        .get("argv")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_default();

    let mut sub_env: HashMap<String, String> = env::vars().collect();
    let augmented_path = search_path(path_env, rules);
    sub_env.insert("PATH".to_string(), augmented_path);

    let err_short: String = if argv.is_empty() {
        "ValueError".to_string()
    } else {
        let mut cmd = Command::new(&argv[0]);
        cmd.args(&argv[1..])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .env_clear()
            .envs(&sub_env);
        match cmd.spawn() {
            Ok(child) => match wait_child_with_timeout(child, timeout_s) {
                Ok(WaitOutcome::Exited {
                    code: 0,
                    stdout,
                    stderr,
                }) => {
                    match extract_seeds_block(
                        &stdout,
                        include_read_instruction,
                        effective_limit,
                        text_limit,
                    ) {
                        Ok(block) => return Ok(block),
                        Err(_) => format_short_error("ValueError", Some(&stderr), Some(&stdout)),
                    }
                }
                Ok(WaitOutcome::Exited {
                    code: _,
                    stdout,
                    stderr,
                }) => format_short_error("CalledProcessError", Some(&stderr), Some(&stdout)),
                Ok(WaitOutcome::TimedOut) => "TimeoutExpired".to_string(),
                Err(_) => "OSError".to_string(),
            },
            Err(_) => "OSError".to_string(),
        }
    };

    if custom_reader.filter(|s| !s.is_empty()).is_none() {
        if let Some(direct) = read_seeds_direct(
            text,
            seeds,
            &sub_env,
            py_exe,
            tools_roots,
            project_root,
            Some(effective_limit),
            text_limit,
            include_read_instruction,
        ) {
            return Ok(direct);
        }
    }

    Ok(format!(
        "The shared seeds could not be read just now ({err_short}). Say that in your reply before you act."
    ))
}

// ------------------------------------------------------------------ Process Error Formatters

fn format_compact_g(val: f64) -> String {
    if (val - val.round()).abs() < 1e-9 && val.abs() < 1e12 {
        format!("{}", val.round() as i64)
    } else {
        let s = format!("{val:.6}");
        s.trim_end_matches('0').trim_end_matches('.').to_string()
    }
}

pub fn format_proc_exit_error(code: i64, stderr: &str) -> String {
    let trimmed: String = stderr.trim().chars().take(200).collect();
    format!("exit {code}: {trimmed}")
}

pub fn format_proc_timeout_error(kind: &str, limit_s: f64) -> String {
    let g = format_compact_g(limit_s);
    match kind {
        "spawn_async" => format!("spawn timed out after {g} s"),
        "spawn_sync" => "spawn timed out".to_string(),
        _ => format!("no end within {g} s: stopped"),
    }
}

// ------------------------------------------------------------------ FFI & Daemon Dispatcher

fn extract_paths(req: &Value) -> Vec<PathBuf> {
    req.get("tools_roots")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
                .map(PathBuf::from)
                .collect()
        })
        .unwrap_or_default()
}

fn extract_env_map(req: &Value) -> HashMap<String, String> {
    if let Some(obj) = req.get("sub_env").and_then(|v| v.as_object()) {
        obj.iter()
            .filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_string())))
            .collect()
    } else {
        env::vars().collect()
    }
}

pub fn dispatch_wake_seeds_op(op: &str, req: &Value) -> Option<Value> {
    match op {
        "wake_seeds_terms" => {
            let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let limit = req.get("limit").and_then(|v| v.as_u64()).unwrap_or(8) as usize;
            Some(json!({ "ok": true, "terms": terms_of(text, limit) }))
        }
        "wake_read_seeds_direct" => {
            let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let seeds = req.get("seeds").unwrap_or(&Value::Null);
            let sub_env = extract_env_map(req);
            let Some(py_exe) = req
                .get("py_exe")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
            else {
                return Some(json!({ "ok": true, "block": Value::Null }));
            };
            let tools_roots = extract_paths(req);
            let project_root = req.get("project_root").and_then(|v| v.as_str()).map(Path::new);
            let limit = req.get("limit").and_then(|v| v.as_u64()).map(|n| n as usize);
            let text_limit = req
                .get("text_limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(DEFAULT_BRIEF_TEXT_LIMIT as u64) as usize;
            let include_read_instruction = req
                .get("include_read_instruction")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            let block = read_seeds_direct(
                text,
                seeds,
                &sub_env,
                py_exe,
                &tools_roots,
                project_root,
                limit,
                text_limit,
                include_read_instruction,
            );
            Some(json!({ "ok": true, "block": block }))
        }
        "wake_seeds_block" => {
            let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let rules = req.get("rules").unwrap_or(&Value::Null);
            let custom_reader = req.get("custom_reader").and_then(|v| v.as_str());
            let py_exe = req
                .get("py_exe")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or("");
            let path_env = req.get("path_env").and_then(|v| v.as_str());
            let tools_roots = extract_paths(req);
            let project_root = req.get("project_root").and_then(|v| v.as_str()).map(Path::new);
            let limit = req.get("limit").and_then(|v| v.as_u64()).map(|n| n as usize);
            let text_limit = req
                .get("text_limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(DEFAULT_BRIEF_TEXT_LIMIT as u64) as usize;
            let include_read_instruction = req
                .get("include_read_instruction")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            match run_seeds_block(
                text,
                rules,
                custom_reader,
                py_exe,
                path_env,
                &tools_roots,
                project_root,
                limit,
                text_limit,
                include_read_instruction,
            ) {
                Ok(block) => Some(json!({ "ok": true, "block": block })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "wake_format_proc_error" => {
            let kind = req.get("kind").and_then(|v| v.as_str()).unwrap_or("exit");
            let msg = if kind == "exit" {
                let code = req.get("returncode").and_then(|v| v.as_i64()).unwrap_or(1);
                let stderr = req.get("stderr").and_then(|v| v.as_str()).unwrap_or("");
                format_proc_exit_error(code, stderr)
            } else {
                let limit_s = req.get("limit_s").and_then(|v| v.as_f64()).unwrap_or(600.0);
                format_proc_timeout_error(kind, limit_s)
            };
            Some(json!({ "ok": true, "message": msg }))
        }
        _ => None,
    }
}

// ------------------------------------------------------------------ Unit Tests

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn terms_of_and_subject_rows_match_seed_citations_contract() {
        assert_eq!(terms_of("hi ok yes", 8), Vec::<String>::new());
        assert_eq!(
            terms_of("Please check deployment status and deployment logs today!", 8),
            vec!["please", "check", "deployment", "status", "logs"]
        );

        let rows = vec![
            json!({"id": "seed:1", "words": "Voice wake decision older", "his_words": null, "at": "2026-12-19T17:00:00Z"}),
            json!({"id": "seed:2", "words": "Unrelated note", "his_words": null, "at": "2026-12-19T19:00:00Z"}),
            json!({"id": "seed:3", "words": "Voice wake decision stands", "his_words": null, "at": "2026-12-19T18:00:00Z"}),
        ];
        let matched = subject_rows(&rows, "voice|wake");
        assert_eq!(matched.len(), 2);
        assert_eq!(matched[0]["id"], "seed:3");
        assert_eq!(matched[1]["id"], "seed:1");
    }

    #[test]
    fn chicago_cst_formatting_handles_standard_and_dst() {
        // Dec 19 2026 18:00 UTC -> CST (UTC-6) = 12:00 PM CST Dec 19 2026
        assert_eq!(
            format_chicago_cst("2026-12-19T18:00:00Z").as_deref(),
            Some("12:00 PM CST Dec 19 2026")
        );
        // Jul 04 2026 18:30 UTC -> CDT (UTC-5) = 01:30 PM CST Jul 04 2026 (literal CST label per seed_citations.py)
        assert_eq!(
            format_chicago_cst("2026-07-04T18:30:00Z").as_deref(),
            Some("01:30 PM CST Jul 04 2026")
        );
        // Missing timezone rejected
        assert!(format_chicago_cst("2026-12-19T18:00:00").is_none());
    }

    #[test]
    fn proc_error_formatters_match_python_contract() {
        assert_eq!(format_proc_exit_error(2, "  boom\n"), "exit 2: boom");
        assert_eq!(
            format_proc_timeout_error("spawn_async", 60.0),
            "spawn timed out after 60 s"
        );
        assert_eq!(format_proc_timeout_error("spawn_sync", 60.0), "spawn timed out");
        assert_eq!(
            format_proc_timeout_error("run", 600.0),
            "no end within 600 s: stopped"
        );
    }
}
