//! Daily live-edit room comment store: JSONL conversation rows + V44 agent-readable SQLite `seeds` rows.
//!
//! Full parity with `room_comments.py` including `0o700` directory / `0o600` file permissions on Unix.

use crate::config::DEFAULT_MAX_COMMENT;
use crate::error::RoomError;
use chrono::{Local, SecondsFormat};
use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use uuid::Uuid;

#[cfg(unix)]
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};

pub const MAX_COMMENT: usize = DEFAULT_MAX_COMMENT;

fn ensure_private_dir(dir: &Path) -> Result<(), RoomError> {
    if dir.exists() {
        return Ok(());
    }
    #[cfg(unix)]
    {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)?;
    }
    #[cfg(not(unix))]
    {
        fs::create_dir_all(dir)?;
    }
    Ok(())
}

fn ensure_seeds_db(db_path: &Path) -> Result<Connection, RoomError> {
    if let Some(parent) = db_path.parent() {
        ensure_private_dir(parent)?;
    }
    let conn = Connection::open(db_path)?;
    conn.execute(
        "CREATE TABLE IF NOT EXISTS seeds (
            id TEXT PRIMARY KEY,
            words TEXT NOT NULL,
            his_words TEXT NOT NULL,
            at TEXT NOT NULL,
            came_from TEXT NOT NULL
        )",
        [],
    )?;
    Ok(conn)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CommentSeedRow {
    pub id: String,
    pub words: String,
    pub his_words: String,
    pub at: String,
    pub came_from: Value,
}

#[derive(Debug, Clone, Default)]
pub struct KeepCommentOptions<'a> {
    pub recipient: &'a str,
    pub step_at: Option<&'a str>,
    pub point: Option<[f64; 2]>,
    pub seed_db_path: Option<&'a Path>,
    pub max_comment_chars: Option<usize>,
}

/// V44: Persist a live-edit room comment as a structured `seeds` row (`how='comment'`) for agents to read.
pub fn write_comment_seed(
    data_dir: &Path,
    words: &str,
    at: Option<&str>,
    recipient: &str,
    step_at: Option<&str>,
    point: Option<[f64; 2]>,
    seed_db_path: Option<&Path>,
) -> Result<CommentSeedRow, RoomError> {
    let now_iso = match at {
        Some(s) if !s.trim().is_empty() => s.to_string(),
        _ => Local::now().to_rfc3339_opts(SecondsFormat::Millis, false),
    };
    let hex = Uuid::new_v4().simple().to_string();
    let seed_id = format!("seed:comment:{}", &hex[..12]);

    let mut came_from = Map::new();
    came_from.insert("how".to_string(), json!("comment"));
    came_from.insert("source".to_string(), json!("live_edit_room"));
    came_from.insert(
        "to".to_string(),
        json!(if recipient.is_empty() {
            "assistant"
        } else {
            recipient
        }),
    );
    if let Some(sa) = step_at {
        came_from.insert("step_at".to_string(), json!(sa));
    }
    if let Some([x, y]) = point {
        if x.is_finite() && y.is_finite() {
            came_from.insert("point".to_string(), json!([x, y]));
        }
    }
    let cf_val = Value::Object(came_from);
    let cf_json = serde_json::to_string(&cf_val)?;

    let db_file: PathBuf = match seed_db_path {
        Some(p) => p.to_path_buf(),
        None => data_dir.join("seeds.sqlite3"),
    };
    let conn = ensure_seeds_db(&db_file)?;
    conn.execute(
        "INSERT INTO seeds (id, words, his_words, at, came_from) VALUES (?1, ?2, ?3, ?4, ?5)",
        params![seed_id, words, words, now_iso, cf_json],
    )?;

    Ok(CommentSeedRow {
        id: seed_id,
        words: words.to_string(),
        his_words: words.to_string(),
        at: now_iso,
        came_from: cf_val,
    })
}

/// Read newest-first `seeds` rows whose `came_from.how == 'comment'`.
pub fn read_comment_seeds(
    data_dir: &Path,
    limit: usize,
    seed_db_path: Option<&Path>,
) -> Result<Vec<CommentSeedRow>, RoomError> {
    let db_file: PathBuf = match seed_db_path {
        Some(p) => p.to_path_buf(),
        None => data_dir.join("seeds.sqlite3"),
    };
    if !db_file.is_file() {
        return Ok(Vec::new());
    }
    let conn = ensure_seeds_db(&db_file)?;
    let mut stmt = conn.prepare(
        "SELECT id, words, his_words, at, came_from FROM seeds ORDER BY at DESC LIMIT ?1",
    )?;
    let rows_iter = stmt.query_map(params![limit as i64], |row| {
        let id: String = row.get(0)?;
        let words: String = row.get(1)?;
        let his_words: String = row.get(2)?;
        let at: String = row.get(3)?;
        let raw_cf: String = row.get(4)?;
        Ok((id, words, his_words, at, raw_cf))
    })?;

    let mut out = Vec::new();
    for item in rows_iter {
        let (id, words, his_words, at, raw_cf) = item?;
        let cf: Value = serde_json::from_str(&raw_cf).unwrap_or_else(|_| json!({}));
        if cf.get("how").and_then(Value::as_str) == Some("comment") {
            out.push(CommentSeedRow {
                id,
                words,
                his_words,
                at,
                came_from: cf,
            });
        }
    }
    Ok(out)
}

fn append_comment_row(data_dir: &Path, words: &str, recipient: &str) -> Result<String, RoomError> {
    let now = Local::now();
    let now_iso = now.to_rfc3339_opts(SecondsFormat::Millis, false);
    let folder = data_dir.join("conversation");
    ensure_private_dir(&folder)?;
    let path = folder.join(format!("{}.jsonl", now.format("%Y-%m-%d")));
    let row = json!({
        "at": now_iso,
        "who": "person",
        "to": if recipient.is_empty() { "assistant" } else { recipient },
        "text": words,
        "how": "comment",
    });
    let line = format!("{}\n", serde_json::to_string(&row)?);

    let mut opts = OpenOptions::new();
    opts.create(true).append(true).write(true);
    #[cfg(unix)]
    {
        opts.mode(0o600);
    }
    let mut fh = opts.open(&path)?;
    fh.write_all(line.as_bytes())?;
    fh.flush()?;
    Ok(now_iso)
}

/// Validate and store a live-edit room comment into BOTH daily JSONL conversation log AND V44 SQLite `seeds`.
pub fn keep_comment(
    data_dir: &Path,
    text: &str,
    opts: &KeepCommentOptions<'_>,
) -> Result<CommentSeedRow, RoomError> {
    let words = text.trim();
    if words.is_empty() {
        return Err(RoomError::EmptyComment);
    }
    let max_chars = opts.max_comment_chars.unwrap_or(MAX_COMMENT);
    let char_count = words.chars().count();
    if char_count > max_chars {
        return Err(RoomError::CommentTooLong {
            actual: char_count,
            max: max_chars,
        });
    }
    let recipient = if opts.recipient.trim().is_empty() {
        "assistant"
    } else {
        opts.recipient.trim()
    };
    let now_iso = append_comment_row(data_dir, words, recipient)?;
    write_comment_seed(
        data_dir,
        words,
        Some(&now_iso),
        recipient,
        opts.step_at,
        opts.point,
        opts.seed_db_path,
    )
}

/// Return comment rows of `day` (default today `YYYY-MM-DD`), oldest first.
pub fn read_comments(data_dir: &Path, day: Option<&str>) -> Result<Vec<Value>, RoomError> {
    let day_str = match day {
        Some(d) if !d.trim().is_empty() => d.trim().to_string(),
        _ => Local::now().format("%Y-%m-%d").to_string(),
    };
    // Guard against path traversal in day parameter
    if day_str.contains('/') || day_str.contains('\\') || day_str.contains("..") {
        return Err(RoomError::InvalidInput {
            reason: format!("invalid day parameter: '{day_str}'"),
        });
    }
    let path = data_dir
        .join("conversation")
        .join(format!("{day_str}.jsonl"));
    if !path.exists() {
        return Ok(Vec::new());
    }
    let content = fs::read_to_string(&path)?;
    let mut out = Vec::new();
    for line in content.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let parsed: Value = serde_json::from_str(trimmed)?;
        if parsed.get("how").and_then(Value::as_str) == Some("comment") {
            out.push(parsed);
        }
    }
    Ok(out)
}
