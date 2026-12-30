//! 3-Tier Long-Horizon Memory Store (Hot Ring + Warm SQLite FTS5 + Cold public.seeds).
//!
//! Full Rust port of `server/memory_store.py` adhering to:
//! - Pattern 30: Bounded `VecDeque` Hot Ring (`HotMemoryRing`, 60-min default window, 512 events, 2 MiB).
//! - Pattern 53: `INTEGER PRIMARY KEY AUTOINCREMENT` vacuum-proof cursor schema (`memory_docs`).
//! - Pattern 57: SQLite production boot pragmas (`journal_mode=WAL`, `synchronous=NORMAL`, `temp_store=MEMORY`).
//! - FTS5 `porter unicode61` virtual table with AI/AD/AU triggers + incremental byte-offset JSONL sync.
//! - Pluggable Tier 3 Cold reader trait (`ColdSeedsReader`) with zero brittle regex gating.

use crate::error::VoiceDeskError;
use chrono::{DateTime, Local, NaiveDateTime, SecondsFormat, TimeZone, Utc};
use regex::Regex;
use rusqlite::{params_from_iter, Connection, ToSql};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::{self, File};
use std::hash::{Hash, Hasher};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

pub const DEFAULT_HOT_WINDOW_MS: u64 = 3_600_000;
pub const DEFAULT_HOT_MAX_EVENTS: usize = 512;
pub const DEFAULT_HOT_MAX_BYTES: usize = 2 * 1024 * 1024;
pub const DEFAULT_RECENT_TURNS: usize = 24;
pub const DEFAULT_FTS_FILENAME: &str = "memory-fts.sqlite";

fn noise_screen_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?i)^\s*display\s+\d+\s+changed\s*$").unwrap())
}

fn fts_token_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"[A-Za-z0-9_]+").unwrap())
}

fn quoted_phrase_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r#""([^"]+)""#).unwrap())
}

pub fn wall_now_secs() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

pub fn iso_from_unix_seconds(ts_epoch: f64) -> String {
    let secs = ts_epoch.trunc() as i64;
    let nanos = ((ts_epoch.fract().abs()) * 1_000_000_000.0) as u32;
    let dt = Utc
        .timestamp_opt(secs, nanos.min(999_999_999))
        .single()
        .unwrap_or_else(Utc::now)
        .with_timezone(&Local);
    dt.to_rfc3339_opts(SecondsFormat::Millis, false)
}

pub fn parse_unix_seconds(raw: Option<&Value>, fallback: Option<f64>) -> f64 {
    if let Some(v) = raw {
        if let Some(n) = v.as_f64() {
            if !v.is_boolean() && n.is_finite() {
                return n;
            }
        }
        if let Some(s) = v.as_str() {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                if let Ok(dt) = DateTime::parse_from_rfc3339(trimmed) {
                    return dt.timestamp() as f64 + (dt.timestamp_subsec_nanos() as f64 / 1e9);
                }
                // Accept naive ISO-8601 timestamps (default UTC, matching memory_store.py).
                for fmt in [
                    "%Y-%m-%dT%H:%M:%S%.f",
                    "%Y-%m-%dT%H:%M:%S",
                    "%Y-%m-%d %H:%M:%S%.f",
                    "%Y-%m-%d %H:%M:%S",
                ] {
                    if let Ok(naive) = NaiveDateTime::parse_from_str(trimmed, fmt) {
                        let dt = naive.and_utc();
                        return dt.timestamp() as f64 + (dt.timestamp_subsec_nanos() as f64 / 1e9);
                    }
                }
            }
        }
    }
    fallback.unwrap_or_else(wall_now_secs)
}

fn clean_str(v: Option<&Value>, limit: usize) -> String {
    let Some(s) = v.and_then(|x| x.as_str()) else {
        return String::new();
    };
    let collapsed: String = s.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        return String::new();
    }
    if collapsed.chars().count() > limit {
        let cut: String = collapsed.chars().take(limit.saturating_sub(1)).collect();
        format!("{}…", cut.trim_end())
    } else {
        collapsed
    }
}

fn extract_url_or_doc(ctx: &Map<String, Value>) -> (String, String) {
    let mut url = String::new();
    let mut doc = String::new();
    let url_keys = ["active_url", "url", "page_url", "tab_url", "browser_url"];
    let doc_keys = [
        "active_doc",
        "document",
        "active_document",
        "file",
        "file_path",
        "doc",
        "cwd",
    ];

    let mut sources: Vec<&Map<String, Value>> = vec![ctx];
    for nk in ["state", "ax_focus", "meta"] {
        if let Some(m) = ctx.get(nk).and_then(|v| v.as_object()) {
            sources.push(m);
        }
    }
    if let Some(windows) = ctx.get("windows").and_then(|v| v.as_array()) {
        let frontmost = ctx
            .get("frontmost_app")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_lowercase();
        for w in windows {
            if let Some(wm) = w.as_object() {
                let owner = wm
                    .get("owner")
                    .or_else(|| wm.get("app"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_lowercase();
                if frontmost.is_empty() || owner == frontmost {
                    sources.push(wm);
                    break;
                }
            }
        }
    }

    for src in sources {
        if url.is_empty() {
            for k in url_keys {
                let cand = clean_str(src.get(k), 200);
                if !cand.is_empty() {
                    url = cand;
                    break;
                }
            }
        }
        if doc.is_empty() {
            for k in doc_keys {
                let cand = clean_str(src.get(k), 200);
                if !cand.is_empty() {
                    doc = cand;
                    break;
                }
            }
        }
        if !url.is_empty() && !doc.is_empty() {
            break;
        }
    }
    (url, doc)
}

/// Build a compact screen-state summary (`App | Window | URL | Doc`), refusing content-free `"display 0 changed"` noise.
pub fn format_screen_summary(ctx: &Value) -> String {
    let Some(map) = ctx.as_object() else {
        return String::new();
    };
    let mut app = clean_str(map.get("frontmost_app").or_else(|| map.get("app")), 80);
    let mut title = clean_str(map.get("window_title").or_else(|| map.get("title")), 160);

    if title.is_empty() {
        if let Some(ax) = map.get("ax_focus").and_then(|v| v.as_object()) {
            title = clean_str(ax.get("title").or_else(|| ax.get("window_title")), 160);
        }
    }
    if app.is_empty() || title.is_empty() {
        if let Some(windows) = map.get("windows").and_then(|v| v.as_array()) {
            for w in windows {
                let Some(wm) = w.as_object() else {
                    continue;
                };
                let w_owner = clean_str(wm.get("owner").or_else(|| wm.get("app")), 80);
                let w_title = clean_str(wm.get("title").or_else(|| wm.get("name")), 160);
                if !app.is_empty() && !w_owner.is_empty() && !w_owner.eq_ignore_ascii_case(&app) {
                    continue;
                }
                if app.is_empty() && !w_owner.is_empty() {
                    app = w_owner;
                }
                if title.is_empty() && !w_title.is_empty() {
                    title = w_title;
                }
                if !app.is_empty() && !title.is_empty() {
                    break;
                }
            }
            if title.is_empty() {
                for w in windows {
                    if let Some(wm) = w.as_object() {
                        let w_title = clean_str(wm.get("title").or_else(|| wm.get("name")), 160);
                        if !w_title.is_empty() {
                            title = w_title;
                            if app.is_empty() {
                                app = clean_str(wm.get("owner").or_else(|| wm.get("app")), 80);
                            }
                            break;
                        }
                    }
                }
            }
        }
    }

    let (url, doc) = extract_url_or_doc(map);
    if noise_screen_re().is_match(&title) {
        title.clear();
    }

    let mut parts = Vec::new();
    if !app.is_empty() {
        parts.push(format!("App: {app}"));
    }
    if !title.is_empty() {
        parts.push(format!("Window: {title}"));
    }
    if !url.is_empty() {
        parts.push(format!("URL: {url}"));
    }
    if !doc.is_empty() && doc != title && doc != url {
        parts.push(format!("Doc: {doc}"));
    }

    let summary = parts.join(" | ");
    if summary.is_empty() || noise_screen_re().is_match(&summary) {
        String::new()
    } else {
        summary
    }
}

/// Convert an arbitrary user query into safe FTS5 MATCH expressions (strict AND, then OR fallback).
pub fn build_fts_queries(raw_query: &str) -> Vec<String> {
    let text = raw_query.trim();
    if text.is_empty() || text == "*" {
        return Vec::new();
    }
    let mut terms = Vec::new();
    for cap in quoted_phrase_re().captures_iter(text) {
        let ph = cap[1].trim();
        let clean: Vec<&str> = fts_token_re().find_iter(ph).map(|m| m.as_str()).collect();
        if !clean.is_empty() {
            terms.push(format!("\"{}\"", clean.join(" ")));
        }
    }
    let remainder = quoted_phrase_re().replace_all(text, " ");
    let mut seen = HashSet::new();
    for m in fts_token_re().find_iter(&remainder) {
        let tok = m.as_str();
        if seen.insert(tok.to_lowercase()) {
            terms.push(format!("\"{tok}\""));
        }
    }
    if terms.is_empty() {
        Vec::new()
    } else if terms.len() == 1 {
        vec![terms[0].clone()]
    } else {
        vec![terms.join(" AND "), terms.join(" OR ")]
    }
}

fn stable_text_hash(s: &str) -> u64 {
    let mut h = std::collections::hash_map::DefaultHasher::new();
    s.hash(&mut h);
    h.finish()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HotMemoryEvent {
    pub seq: u64,
    pub ts_epoch: f64,
    pub at: String,
    pub monotonic_ms: u64,
    pub source: String,
    pub speaker: String,
    pub actor: String,
    pub text: String,
    pub meta: Value,
}

impl HotMemoryEvent {
    pub fn approx_bytes(&self) -> usize {
        96 + self.at.len()
            + self.source.len()
            + self.speaker.len()
            + self.actor.len()
            + self.text.len()
    }
}

/// Pattern 30: Tier 1 Bounded `VecDeque` Hot Ring Buffer.
pub struct HotMemoryRing {
    pub window_ms: u64,
    pub max_events: usize,
    pub max_bytes: usize,
    origin: Instant,
    events: VecDeque<HotMemoryEvent>,
    seq: u64,
    last_ms: Option<u64>,
    total_bytes: usize,
    last_screen_summary: String,
}

impl HotMemoryRing {
    pub fn new(window_ms: u64, max_events: usize, max_bytes: usize) -> Self {
        Self {
            window_ms,
            max_events: max_events.max(1),
            max_bytes: max_bytes.max(4096),
            origin: Instant::now(),
            events: VecDeque::new(),
            seq: 0,
            last_ms: None,
            total_bytes: 0,
            last_screen_summary: String::new(),
        }
    }

    fn now_ms(&mut self) -> u64 {
        let raw = self.origin.elapsed().as_millis() as u64;
        let eff = match self.last_ms {
            Some(prev) if raw < prev => prev,
            _ => raw,
        };
        self.last_ms = Some(eff);
        eff
    }

    #[allow(clippy::too_many_arguments)]
    pub fn record(
        &mut self,
        source: &str,
        speaker: &str,
        actor: &str,
        text: &str,
        at: Option<&str>,
        ts_epoch: Option<f64>,
        monotonic_ms: Option<u64>,
        meta: Value,
    ) -> Option<HotMemoryEvent> {
        let clean_text = text.trim();
        if clean_text.is_empty() {
            return None;
        }
        let clean_source = {
            let s = source.trim();
            if s.is_empty() { "voice" } else { s }
        };
        if clean_source == "screen" && noise_screen_re().is_match(clean_text) {
            return None;
        }
        if clean_source == "screen" && clean_text == self.last_screen_summary {
            return None;
        }

        let now_unix_seconds = ts_epoch.unwrap_or_else(|| {
            parse_unix_seconds(at.map(|s| Value::String(s.to_string())).as_ref(), None)
        });
        let iso_at = at
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| iso_from_unix_seconds(now_unix_seconds));
        let now_mono = match monotonic_ms {
            Some(m) => m.max(self.last_ms.unwrap_or(0)),
            None => self.now_ms(),
        };
        self.last_ms = Some(now_mono);
        self.seq += 1;

        let ev = HotMemoryEvent {
            seq: self.seq,
            ts_epoch: now_unix_seconds,
            at: iso_at,
            monotonic_ms: now_mono,
            source: clean_source.to_string(),
            speaker: {
                let s = speaker.trim();
                if s.is_empty() { "person" } else { s }.to_string()
            },
            actor: actor.trim().to_string(),
            text: clean_text.to_string(),
            meta,
        };
        self.total_bytes += ev.approx_bytes();
        self.events.push_back(ev.clone());
        if clean_source == "screen" {
            self.last_screen_summary = clean_text.to_string();
        }
        while self.events.len() > self.max_events {
            if let Some(evicted) = self.events.pop_front() {
                self.total_bytes = self.total_bytes.saturating_sub(evicted.approx_bytes());
            }
        }
        while self.total_bytes > self.max_bytes && self.events.len() > 1 {
            if let Some(evicted) = self.events.pop_front() {
                self.total_bytes = self.total_bytes.saturating_sub(evicted.approx_bytes());
            }
        }
        Some(ev)
    }

    pub fn recent(
        &mut self,
        limit: Option<usize>,
        window_ms: Option<u64>,
        sources: Option<&[String]>,
    ) -> Vec<HotMemoryEvent> {
        let now_ms = self.now_ms();
        let eff_window = window_ms.unwrap_or(self.window_ms);
        let src_set: Option<HashSet<&str>> =
            sources.map(|arr| arr.iter().map(|s| s.trim()).filter(|s| !s.is_empty()).collect());
        let mut out: Vec<HotMemoryEvent> = self
            .events
            .iter()
            .filter(|ev| {
                if eff_window > 0 && now_ms.saturating_sub(ev.monotonic_ms) > eff_window {
                    return false;
                }
                if let Some(ref ss) = src_set {
                    if !ss.contains(ev.source.as_str()) {
                        return false;
                    }
                }
                true
            })
            .cloned()
            .collect();
        if let Some(lim) = limit {
            if out.len() > lim {
                out = out.split_off(out.len() - lim);
            }
        }
        out
    }

    pub fn stats(&self) -> Value {
        json!({
            "size": self.events.len(),
            "max_events": self.max_events,
            "window_ms": self.window_ms,
            "bytes": self.total_bytes,
            "max_bytes": self.max_bytes,
            "last_seq": self.seq,
        })
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MemoryHit {
    pub id: String,
    pub at: String,
    pub ts_epoch: f64,
    pub age_s: Option<f64>,
    pub source: String,
    pub speaker: String,
    pub actor: String,
    pub text: String,
    pub tier: String,
    pub score: f64,
    pub meta: Value,
}

/// Pattern 53 & 57: Tier 2 Warm SQLite FTS5 Index.
pub struct WarmFTSIndex {
    pub data_dir: PathBuf,
    pub db_path: PathBuf,
    conn: Mutex<Option<Connection>>,
}

impl WarmFTSIndex {
    pub fn new(data_dir: impl AsRef<Path>, db_path: Option<PathBuf>) -> Self {
        let dd = data_dir.as_ref().to_path_buf();
        let db = db_path.unwrap_or_else(|| dd.join(DEFAULT_FTS_FILENAME));
        Self {
            data_dir: dd,
            db_path: db,
            conn: Mutex::new(None),
        }
    }

    fn ensure_conn<'a>(
        &self,
        guard: &'a mut Option<Connection>,
    ) -> Result<&'a mut Connection, VoiceDeskError> {
        if guard.is_none() {
            if let Some(parent) = self.db_path.parent() {
                fs::create_dir_all(parent).map_err(|e| VoiceDeskError::Io {
                    message: format!("mkdir {}: {e}", parent.display()),
                })?;
            }
            let conn = Connection::open(&self.db_path).map_err(|e| VoiceDeskError::Sqlite {
                message: e.to_string(),
            })?;
            // Pattern 57 production SQLite boot sequence + Pattern 53 AUTOINCREMENT cursor schema
            conn.execute_batch(
                "
                PRAGMA journal_mode=WAL;
                PRAGMA synchronous=NORMAL;
                PRAGMA temp_store=MEMORY;
                PRAGMA busy_timeout=5000;

                CREATE TABLE IF NOT EXISTS memory_docs (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    doc_key TEXT UNIQUE,
                    ts_epoch REAL NOT NULL,
                    at TEXT NOT NULL,
                    source TEXT NOT NULL,
                    speaker TEXT NOT NULL,
                    actor TEXT NOT NULL,
                    text TEXT NOT NULL,
                    meta_json TEXT NOT NULL DEFAULT '{}'
                );
                CREATE INDEX IF NOT EXISTS idx_memory_docs_ts ON memory_docs(ts_epoch DESC);
                CREATE INDEX IF NOT EXISTS idx_memory_docs_source ON memory_docs(source, ts_epoch DESC);

                CREATE VIRTUAL TABLE IF NOT EXISTS memory_fts USING fts5(
                    text,
                    speaker,
                    actor,
                    source,
                    content='memory_docs',
                    content_rowid='id',
                    tokenize='porter unicode61'
                );

                CREATE TRIGGER IF NOT EXISTS memory_docs_ai AFTER INSERT ON memory_docs BEGIN
                    INSERT INTO memory_fts(rowid, text, speaker, actor, source)
                    VALUES (new.id, new.text, new.speaker, new.actor, new.source);
                END;
                CREATE TRIGGER IF NOT EXISTS memory_docs_ad AFTER DELETE ON memory_docs BEGIN
                    INSERT INTO memory_fts(memory_fts, rowid, text, speaker, actor, source)
                    VALUES ('delete', old.id, old.text, old.speaker, old.actor, old.source);
                END;
                CREATE TRIGGER IF NOT EXISTS memory_docs_au AFTER UPDATE ON memory_docs BEGIN
                    INSERT INTO memory_fts(memory_fts, rowid, text, speaker, actor, source)
                    VALUES ('delete', old.id, old.text, old.speaker, old.actor, old.source);
                    INSERT INTO memory_fts(rowid, text, speaker, actor, source)
                    VALUES (new.id, new.text, new.speaker, new.actor, new.source);
                END;

                CREATE TABLE IF NOT EXISTS ingest_state (
                    path TEXT PRIMARY KEY,
                    offset_bytes INTEGER NOT NULL,
                    mtime_ns INTEGER NOT NULL,
                    size_bytes INTEGER NOT NULL
                );
                ",
            )
            .map_err(|e| VoiceDeskError::Sqlite {
                message: e.to_string(),
            })?;
            *guard = Some(conn);
        }
        Ok(guard.as_mut().unwrap())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn index_event(
        &self,
        doc_key: &str,
        ts_epoch: f64,
        at: &str,
        source: &str,
        speaker: &str,
        actor: &str,
        text: &str,
        meta: &Value,
    ) -> Result<bool, VoiceDeskError> {
        let clean_text = text.trim();
        if clean_text.is_empty() {
            return Ok(false);
        }
        if source == "screen" && noise_screen_re().is_match(clean_text) {
            return Ok(false);
        }
        let mut guard = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let conn = self.ensure_conn(&mut guard)?;
        let changed = conn
            .execute(
                "INSERT OR IGNORE INTO memory_docs(doc_key, ts_epoch, at, source, speaker, actor, text, meta_json)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                rusqlite::params![
                    doc_key,
                    ts_epoch,
                    at,
                    if source.is_empty() { "voice" } else { source },
                    speaker,
                    actor,
                    clean_text,
                    serde_json::to_string(meta).unwrap_or_else(|_| "{}".to_string()),
                ],
            )
            .map_err(|e| VoiceDeskError::Sqlite {
                message: e.to_string(),
            })?;
        Ok(changed > 0)
    }

    fn source_files(&self) -> Vec<(&'static str, PathBuf)> {
        let mut files = Vec::new();
        let conv_dir = self.data_dir.join("conversation");
        if conv_dir.is_dir() {
            if let Ok(rd) = fs::read_dir(&conv_dir) {
                let mut jsonls: Vec<PathBuf> = rd
                    .filter_map(|e| e.ok().map(|x| x.path()))
                    .filter(|p| {
                        p.is_file()
                            && p.extension()
                                .and_then(|e| e.to_str())
                                .map(|e| e == "jsonl")
                                .unwrap_or(false)
                    })
                    .collect();
                jsonls.sort();
                for p in jsonls {
                    files.push(("conversation", p));
                }
            }
        }
        let step_log = self.data_dir.join("step-log.jsonl");
        if step_log.is_file() {
            files.push(("step", step_log));
        }
        files
    }

    fn row_to_doc(
        kind: &str,
        filename: &str,
        line_offset: u64,
        obj: &Map<String, Value>,
        fallback_ts: f64,
    ) -> Option<(String, f64, String, String, String, String, String, String)> {
        if kind == "conversation" {
            let text = obj.get("text").and_then(|v| v.as_str())?.trim().to_string();
            if text.is_empty() {
                return None;
            }
            let speaker = obj
                .get("speaker")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("person")
                .to_string();
            let actor = obj
                .get("name")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .unwrap_or("")
                .to_string();
            let how = obj
                .get("how")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("spoken")
                .to_string();
            let ts_epoch = parse_unix_seconds(obj.get("at"), Some(fallback_ts));
            let at_str = obj
                .get("at")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from)
                .unwrap_or_else(|| iso_from_unix_seconds(ts_epoch));
            let doc_key = format!(
                "turn:{at_str}:{speaker}:{actor}:{}",
                stable_text_hash(&text)
            );
            let mut meta = json!({
                "file": filename,
                "offset": line_offset,
                "how": how,
                "session": obj.get("session").and_then(|v| v.as_str()).unwrap_or(""),
            });
            if let Some(audio) = obj.get("audio") {
                meta["audio"] = audio.clone();
            }
            return Some((
                doc_key,
                ts_epoch,
                at_str,
                how,
                speaker,
                actor,
                text,
                meta.to_string(),
            ));
        }

        let step = obj.get("step").and_then(|v| v.as_str()).unwrap_or("").trim();
        let agent = obj.get("agent").and_then(|v| v.as_str()).unwrap_or("").trim();
        let outcome = obj
            .get("outcome")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim();
        let reason = obj.get("reason").and_then(|v| v.as_str()).unwrap_or("").trim();
        let error = obj.get("error").and_then(|v| v.as_str()).unwrap_or("").trim();
        let mut parts = Vec::new();
        if !step.is_empty() {
            parts.push(step.to_string());
        }
        if !outcome.is_empty() {
            parts.push(format!("outcome={outcome}"));
        }
        if !reason.is_empty() {
            parts.push(reason.to_string());
        }
        if !error.is_empty() {
            parts.push(error.to_string());
        }
        if parts.is_empty() {
            return None;
        }
        let text = parts.join(" | ");
        let ts_epoch = parse_unix_seconds(obj.get("at"), Some(fallback_ts));
        let at_str = obj
            .get("at")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| iso_from_unix_seconds(ts_epoch));
        let doc_key = format!("step:{filename}:{line_offset}");
        let meta = json!({
            "file": filename,
            "offset": line_offset,
            "outcome": outcome,
            "point": obj.get("point").cloned().unwrap_or(Value::Null),
        });
        Some((
            doc_key,
            ts_epoch,
            at_str,
            "step".to_string(),
            "ai".to_string(),
            agent.to_string(),
            text,
            meta.to_string(),
        ))
    }

    pub fn sync(&self) -> Result<(usize, usize), VoiceDeskError> {
        let mut guard = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let conn = self.ensure_conn(&mut guard)?;

        let mut state_rows: HashMap<String, (u64, i64, u64)> = HashMap::new();
        {
            let mut stmt = conn
                .prepare("SELECT path, offset_bytes, mtime_ns, size_bytes FROM ingest_state")
                .map_err(|e| VoiceDeskError::Sqlite {
                    message: e.to_string(),
                })?;
            let iter = stmt
                .query_map([], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, i64>(1)? as u64,
                        r.get::<_, i64>(2)?,
                        r.get::<_, i64>(3)? as u64,
                    ))
                })
                .map_err(|e| VoiceDeskError::Sqlite {
                    message: e.to_string(),
                })?;
            for row in iter.flatten() {
                state_rows.insert(row.0, (row.1, row.2, row.3));
            }
        }

        let mut files_checked = 0usize;
        let mut pending_docs = Vec::new();
        let mut updated_states = Vec::new();

        for (kind, path) in self.source_files() {
            files_checked += 1;
            let Ok(meta) = fs::metadata(&path) else {
                continue;
            };
            let size = meta.len();
            let mtime_ns = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_nanos() as i64)
                .unwrap_or(0);
            let fallback_ts = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_secs_f64())
                .unwrap_or_else(wall_now_secs);
            let key = path.display().to_string();

            if let Some(&(prev_off, prev_m, prev_sz)) = state_rows.get(&key) {
                if prev_m == mtime_ns && prev_sz == size {
                    let _ = prev_off;
                    continue;
                }
            }
            let mut offset = state_rows.get(&key).map(|x| x.0).unwrap_or(0);
            if size < offset {
                offset = 0;
            }
            let Ok(mut fh) = File::open(&path) else {
                continue;
            };
            if fh.seek(SeekFrom::Start(offset)).is_err() {
                continue;
            }
            let mut raw = Vec::new();
            if fh.read_to_end(&mut raw).is_err() {
                continue;
            }
            if raw.is_empty() {
                updated_states.push((key, offset, mtime_ns, size));
                continue;
            }

            let (chunk, new_offset) = if let Some(last_nl) = raw.iter().rposition(|&b| b == b'\n') {
                (&raw[..=last_nl], offset + (last_nl as u64) + 1)
            } else {
                let trimmed_end = String::from_utf8_lossy(&raw).trim().ends_with('}');
                if size == offset + (raw.len() as u64) && trimmed_end {
                    (&raw[..], offset + raw.len() as u64)
                } else {
                    continue;
                }
            };

            let fname = path
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default();
            let mut cursor = offset;
            for line_slice in chunk.split_inclusive(|&b| b == b'\n') {
                let line_off = cursor;
                cursor += line_slice.len() as u64;
                let line = String::from_utf8_lossy(line_slice);
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                if let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(trimmed) {
                    if let Some(doc) = Self::row_to_doc(kind, &fname, line_off, &obj, fallback_ts) {
                        pending_docs.push(doc);
                    }
                }
            }
            updated_states.push((key, new_offset, mtime_ns, size));
        }

        let mut rows_indexed = 0usize;
        if !pending_docs.is_empty() || !updated_states.is_empty() {
            let tx = conn.transaction().map_err(|e| VoiceDeskError::Sqlite {
                message: e.to_string(),
            })?;
            {
                let mut ins = tx
                    .prepare(
                        "INSERT OR IGNORE INTO memory_docs(doc_key, ts_epoch, at, source, speaker, actor, text, meta_json)
                         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                    )
                    .map_err(|e| VoiceDeskError::Sqlite {
                        message: e.to_string(),
                    })?;
                for d in &pending_docs {
                    if let Ok(n) = ins.execute(rusqlite::params![d.0, d.1, d.2, d.3, d.4, d.5, d.6, d.7]) {
                        rows_indexed += n;
                    }
                }
            }
            {
                let mut ups = tx
                    .prepare(
                        "INSERT INTO ingest_state(path, offset_bytes, mtime_ns, size_bytes)
                         VALUES (?1, ?2, ?3, ?4)
                         ON CONFLICT(path) DO UPDATE SET
                             offset_bytes=excluded.offset_bytes,
                             mtime_ns=excluded.mtime_ns,
                             size_bytes=excluded.size_bytes",
                    )
                    .map_err(|e| VoiceDeskError::Sqlite {
                        message: e.to_string(),
                    })?;
                for st in &updated_states {
                    let _ = ups.execute(rusqlite::params![st.0, st.1 as i64, st.2, st.3 as i64]);
                }
            }
            tx.commit().map_err(|e| VoiceDeskError::Sqlite {
                message: e.to_string(),
            })?;
        }
        Ok((files_checked, rows_indexed))
    }

    pub fn search(
        &self,
        query: &str,
        since_hours: Option<f64>,
        sources: Option<&[String]>,
        limit: usize,
        auto_sync: bool,
    ) -> Result<Vec<MemoryHit>, VoiceDeskError> {
        if auto_sync {
            let _ = self.sync();
        }
        let lim = limit.clamp(1, 200) as i64;
        let now = wall_now_secs();
        let min_ts = since_hours.map(|h| now - h * 3600.0);
        let src_list: Vec<String> = sources
            .map(|arr| {
                arr.iter()
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect()
            })
            .unwrap_or_default();

        let fts_queries = build_fts_queries(query);
        let mut guard = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let conn = self.ensure_conn(&mut guard)?;

        let mut where_parts: Vec<String> = Vec::new();
        if min_ts.is_some() {
            where_parts.push("d.ts_epoch >= ?".to_string());
        }
        if !src_list.is_empty() {
            let placeholders = vec!["?"; src_list.len()].join(",");
            where_parts.push(format!("d.source IN ({placeholders})"));
        }
        let extra_where = if where_parts.is_empty() {
            String::new()
        } else {
            format!(" AND {}", where_parts.join(" AND "))
        };

        let mut raw_rows: Vec<(i64, f64, String, String, String, String, String, String, f64)> =
            Vec::new();

        if fts_queries.is_empty() {
            let sql = format!(
                "SELECT d.id, d.ts_epoch, d.at, d.source, d.speaker, d.actor, d.text, d.meta_json, 0.0 AS score
                 FROM memory_docs d
                 WHERE 1=1 {extra_where}
                 ORDER BY d.ts_epoch DESC, d.id DESC
                 LIMIT ?"
            );
            let mut params_box: Vec<Box<dyn ToSql>> = Vec::new();
            if let Some(mt) = min_ts {
                params_box.push(Box::new(mt));
            }
            for s in &src_list {
                params_box.push(Box::new(s.clone()));
            }
            params_box.push(Box::new(lim));
            let mut stmt = conn.prepare(&sql).map_err(|e| VoiceDeskError::Sqlite {
                message: e.to_string(),
            })?;
            let iter = stmt
                .query_map(params_from_iter(params_box.iter().map(|b| b.as_ref())), |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                        r.get(7)?,
                        r.get(8)?,
                    ))
                })
                .map_err(|e| VoiceDeskError::Sqlite {
                    message: e.to_string(),
                })?;
            for r in iter.flatten() {
                raw_rows.push(r);
            }
        } else {
            for expr in fts_queries {
                let sql = format!(
                    "SELECT d.id, d.ts_epoch, d.at, d.source, d.speaker, d.actor, d.text, d.meta_json,
                            bm25(memory_fts) AS score
                     FROM memory_fts
                     JOIN memory_docs d ON d.id = memory_fts.rowid
                     WHERE memory_fts MATCH ? {extra_where}
                     ORDER BY score ASC, d.ts_epoch DESC
                     LIMIT ?"
                );
                let mut params_box: Vec<Box<dyn ToSql>> = Vec::new();
                params_box.push(Box::new(expr));
                if let Some(mt) = min_ts {
                    params_box.push(Box::new(mt));
                }
                for s in &src_list {
                    params_box.push(Box::new(s.clone()));
                }
                params_box.push(Box::new(lim));
                if let Ok(mut stmt) = conn.prepare(&sql) {
                    if let Ok(iter) =
                        stmt.query_map(params_from_iter(params_box.iter().map(|b| b.as_ref())), |r| {
                            Ok((
                                r.get(0)?,
                                r.get(1)?,
                                r.get(2)?,
                                r.get(3)?,
                                r.get(4)?,
                                r.get(5)?,
                                r.get(6)?,
                                r.get(7)?,
                                r.get(8)?,
                            ))
                        })
                    {
                        for r in iter.flatten() {
                            raw_rows.push(r);
                        }
                    }
                }
                if !raw_rows.is_empty() {
                    break;
                }
            }
        }

        let hits = raw_rows
            .into_iter()
            .map(|(id, ts, at, source, speaker, actor, text, meta_json, score)| {
                let meta = serde_json::from_str(&meta_json).unwrap_or_else(|_| json!({}));
                MemoryHit {
                    id: format!("warm:{id}"),
                    at,
                    ts_epoch: ts,
                    age_s: Some(((now - ts).max(0.0) * 10.0).round() / 10.0),
                    source,
                    speaker,
                    actor,
                    text,
                    tier: "warm".to_string(),
                    score: (score * 10_000.0).round() / 10_000.0,
                    meta,
                }
            })
            .collect();
        Ok(hits)
    }

    pub fn count(&self) -> Result<i64, VoiceDeskError> {
        let mut guard = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let conn = self.ensure_conn(&mut guard)?;
        conn.query_row("SELECT COUNT(*) FROM memory_docs", [], |r| r.get(0))
            .map_err(|e| VoiceDeskError::Sqlite {
                message: e.to_string(),
            })
    }

    pub fn close(&self) {
        let mut guard = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        *guard = None;
    }
}

/// Pluggable Tier 3 Cold reader (e.g., `public.seeds` Postgres adapter or test fixture).
pub trait ColdSeedsReader: Send + Sync {
    fn query_seeds(&self, query: &str, limit: usize) -> Result<Vec<MemoryHit>, VoiceDeskError>;
}

/// Unified 3-Tier Long-Horizon Memory (Hot Ring + Warm SQLite FTS5 + Cold public.seeds).
pub struct MemoryStore {
    pub data_dir: PathBuf,
    pub hot: HotMemoryRing,
    pub warm: WarmFTSIndex,
    pub cold_seeds_enabled: bool,
    cold_reader: Option<Arc<dyn ColdSeedsReader>>,
}

impl MemoryStore {
    pub fn new(
        data_dir: impl AsRef<Path>,
        hot_window_ms: Option<u64>,
        hot_max_events: Option<usize>,
        fts_path: Option<PathBuf>,
        cold_seeds_enabled: bool,
        cold_reader: Option<Arc<dyn ColdSeedsReader>>,
    ) -> Self {
        let dd = data_dir.as_ref().to_path_buf();
        Self {
            hot: HotMemoryRing::new(
                hot_window_ms.unwrap_or(DEFAULT_HOT_WINDOW_MS),
                hot_max_events.unwrap_or(DEFAULT_HOT_MAX_EVENTS),
                DEFAULT_HOT_MAX_BYTES,
            ),
            warm: WarmFTSIndex::new(&dd, fts_path),
            data_dir: dd,
            cold_seeds_enabled,
            cold_reader,
        }
    }

    pub fn close(&self) {
        self.warm.close();
    }

    pub fn cold_enabled(&self, include_cold: Option<bool>) -> bool {
        include_cold.unwrap_or(self.cold_seeds_enabled)
    }

    pub fn observe_turn(
        &mut self,
        speaker: &str,
        actor_name: Option<&str>,
        text: &str,
        how: &str,
        at: Option<&str>,
        ts_epoch: Option<f64>,
    ) -> Option<HotMemoryEvent> {
        self.observe_turn_with_audio(speaker, actor_name, text, how, at, ts_epoch, None)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn observe_turn_with_audio(
        &mut self,
        speaker: &str,
        actor_name: Option<&str>,
        text: &str,
        how: &str,
        at: Option<&str>,
        ts_epoch: Option<f64>,
        audio: Option<&str>,
    ) -> Option<HotMemoryEvent> {
        let clean = text.trim();
        if clean.is_empty() {
            return None;
        }
        let actor = actor_name.unwrap_or("").trim();
        let eff_how = if how.trim().is_empty() { "spoken" } else { how.trim() };
        let mut meta = json!({ "how": eff_how });
        if let Some(a) = audio.map(str::trim).filter(|s| !s.is_empty()) {
            meta["audio"] = Value::String(a.to_string());
        }
        let ev = self.hot.record(
            eff_how,
            speaker,
            actor,
            clean,
            at,
            ts_epoch,
            None,
            meta.clone(),
        )?;
        let doc_key = format!(
            "turn:{}:{}:{}:{}",
            ev.at,
            ev.speaker,
            ev.actor,
            stable_text_hash(&ev.text)
        );
        let _ = self.warm.index_event(
            &doc_key,
            ev.ts_epoch,
            &ev.at,
            &ev.source,
            &ev.speaker,
            &ev.actor,
            &ev.text,
            &meta,
        );
        Some(ev)
    }

    pub fn observe_screen(
        &mut self,
        ctx: &Value,
        payload_ref: Option<&str>,
        at: Option<&str>,
        ts_epoch: Option<f64>,
    ) -> Option<String> {
        let summary = format_screen_summary(ctx);
        if summary.is_empty() {
            return None;
        }
        let mut meta = Map::new();
        if let Some(pr) = payload_ref {
            meta.insert("payload_ref".to_string(), Value::String(pr.to_string()));
        }
        for k in ["frontmost_app", "window_title", "active_url", "active_doc"] {
            if let Some(v) = ctx.get(k) {
                if !v.is_null() {
                    meta.insert(k.to_string(), v.clone());
                }
            }
        }
        let meta_val = Value::Object(meta);
        let actor = ctx
            .get("frontmost_app")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim();
        let ev = self.hot.record(
            "screen",
            "screen",
            actor,
            &summary,
            at,
            ts_epoch,
            None,
            meta_val.clone(),
        )?;
        let doc_key = format!("screen:{}:{}", ev.at, stable_text_hash(&ev.text));
        let _ = self.warm.index_event(
            &doc_key,
            ev.ts_epoch,
            &ev.at,
            "screen",
            "screen",
            &ev.actor,
            &ev.text,
            &meta_val,
        );
        Some(summary)
    }

    pub fn recall_memory(
        &mut self,
        query: &str,
        since_hours: Option<f64>,
        limit: usize,
        include_cold: Option<bool>,
        sources: Option<&[String]>,
    ) -> Value {
        let t0 = Instant::now();
        let lim = limit.clamp(1, 200);
        let now = wall_now_secs();
        let min_ts = since_hours.map(|h| now - h * 3600.0);
        let mut tiers_searched = vec!["hot".to_string(), "warm".to_string()];

        let warm_hits = self
            .warm
            .search(query, since_hours, sources, lim, true)
            .unwrap_or_default();
        let mut seen: HashSet<(String, String)> = warm_hits
            .iter()
            .map(|h| (h.at.clone(), h.text.clone()))
            .collect();
        let mut hits = warm_hits;

        let q_tokens: Vec<String> = fts_token_re()
            .find_iter(query)
            .map(|m| m.as_str().to_lowercase())
            .collect();
        let hot_recent = self.hot.recent(None, None, sources);
        for ev in hot_recent.into_iter().rev() {
            if let Some(mt) = min_ts {
                if ev.ts_epoch < mt {
                    continue;
                }
            }
            let sig = (ev.at.clone(), ev.text.clone());
            if seen.contains(&sig) {
                continue;
            }
            let hay = format!("{} {} {} {}", ev.text, ev.actor, ev.speaker, ev.source).to_lowercase();
            if !q_tokens.is_empty() && !q_tokens.iter().any(|t| hay.contains(t)) {
                continue;
            }
            seen.insert(sig);
            hits.push(MemoryHit {
                id: format!("hot:{}", ev.seq),
                at: ev.at,
                ts_epoch: ev.ts_epoch,
                age_s: Some(((now - ev.ts_epoch).max(0.0) * 10.0).round() / 10.0),
                source: ev.source,
                speaker: ev.speaker,
                actor: ev.actor,
                text: ev.text,
                tier: "hot".to_string(),
                score: 0.0,
                meta: ev.meta,
            });
        }

        let mut cold_status = "disabled".to_string();
        let use_cold = include_cold.unwrap_or(self.cold_seeds_enabled);
        if use_cold && !query.trim().is_empty() && query.trim() != "*" {
            tiers_searched.push("cold".to_string());
            if let Some(ref reader) = self.cold_reader {
                match reader.query_seeds(query, lim) {
                    Ok(rows) => {
                        cold_status = "ok".to_string();
                        for r in rows {
                            if let Some(mt) = min_ts {
                                if r.ts_epoch > 0.0 && r.ts_epoch < mt {
                                    continue;
                                }
                            }
                            let sig = (r.at.clone(), r.text.clone());
                            if seen.insert(sig) {
                                hits.push(r);
                            }
                        }
                    }
                    Err(e) => {
                        cold_status = format!("unavailable:{}", e.code_string());
                    }
                }
            } else {
                cold_status = "no_reader".to_string();
            }
        }

        hits.truncate(lim);
        let elapsed_ms = (t0.elapsed().as_secs_f64() * 1000.0 * 1000.0).round() / 1000.0;
        json!({
            "ok": true,
            "query": query,
            "since_hours": since_hours,
            "limit": lim,
            "count": hits.len(),
            "elapsed_ms": elapsed_ms,
            "tiers_searched": tiers_searched,
            "cold_status": cold_status,
            "hits": hits,
        })
    }
}
