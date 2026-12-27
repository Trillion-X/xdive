//! Pure-Rust local SQLite FTS5 `screen_fact` + Auto-Dream memory store (`memory-fts.sqlite3`).
//!
//! Extracted cleanly from the pure local memory capability (`screen_facts`, FTS5/BM25 multi-query
//! recall, fail-closed sensitive-app blocklist, redact-before-truncate secret scrubbing, frame-hash
//! deduplication, and pure-SQLite transactional Auto-Dream consolidation).
//!
//! Zero embedded coordinator harness, zero LLM loop, zero `:8181`, zero extra Cargo dependencies:
//! links directly against system `libsqlite3` (FTS5 built in on macOS & modern Linux).

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::{c_char, c_int, c_void};
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

pub const DEFAULT_MEMORY_DB_FILENAME: &str = "memory-fts.sqlite3";
pub const DEFAULT_CAPABILITIES_SETTINGS_FILENAME: &str = "capabilities-settings.json";
/// Default post-action settle delay for passive `screen_fact` captures (`500 ms`).
pub const DEFAULT_SCREEN_FACT_SETTLE_DELAY_MS: u64 = 500;
/// Maximum character length of a stored redacted `screen_fact`.
pub const DEFAULT_SCREEN_FACT_MAX_CHARS: usize = 2_000;
/// Maximum number of individual distinctive token sub-queries used in `search_facts`.
const MULTI_QUERY_MAX_TOKENS: usize = 6;
/// Default fail-closed sensitive app deny list (case-insensitive substring match).
pub const DEFAULT_SENSITIVE_APP_DENY_LIST: &[&str] = &[
    "1password",
    "keychain access",
    "bitwarden",
    "passwords",
    "keepass",
    "keepassxc",
    "lastpass",
    "dashlane",
    "proton pass",
    "signal",
    "banking",
    "apple pay",
    "wallet",
    "authenticator",
    "authy",
];

const RECALL_STOPWORDS: &[&str] = &[
    "a", "an", "the", "and", "or", "for", "that", "this", "these", "those", "with", "from",
    "what", "when", "where", "which", "who", "whom", "whose", "how", "why", "did", "does", "do",
    "was", "were", "are", "is", "be", "been", "being", "have", "has", "had", "can", "could",
    "will", "would", "shall", "should", "may", "might", "must", "into", "onto", "about", "over",
    "under", "after", "before", "between", "yesterday", "today", "tomorrow", "last", "you",
    "your", "yours", "our", "ours", "their", "theirs", "its", "my", "mine", "me", "we", "us",
    "not", "but", "also", "just", "there", "here", "then", "than", "them", "they", "in", "on",
    "at", "to", "of", "by", "as", "it", "if",
];

// ---------------------------------------------------------------------------
// Minimal safe C-ABI bindings to system libsqlite3 (zero extra Cargo crates)
// ---------------------------------------------------------------------------

#[repr(C)]
struct Sqlite3 {
    _private: [u8; 0],
}

#[repr(C)]
struct Sqlite3Stmt {
    _private: [u8; 0],
}

const SQLITE_OK: c_int = 0;
const SQLITE_ROW: c_int = 100;
const SQLITE_DONE: c_int = 101;
const SQLITE_OPEN_READWRITE: c_int = 0x0000_0002;
const SQLITE_OPEN_CREATE: c_int = 0x0000_0004;
const SQLITE_OPEN_FULLMUTEX: c_int = 0x0001_0000;

type SqliteDestructor = Option<unsafe extern "C" fn(*mut c_void)>;

fn sqlite_transient() -> SqliteDestructor {
    // SQLITE_TRANSIENT == ((sqlite3_destructor_type)-1)
    unsafe { std::mem::transmute::<isize, SqliteDestructor>(-1) }
}

#[link(name = "sqlite3")]
extern "C" {
    fn sqlite3_open_v2(
        filename: *const c_char,
        pp_db: *mut *mut Sqlite3,
        flags: c_int,
        z_vfs: *const c_char,
    ) -> c_int;
    fn sqlite3_close(db: *mut Sqlite3) -> c_int;
    fn sqlite3_busy_timeout(db: *mut Sqlite3, ms: c_int) -> c_int;
    fn sqlite3_errmsg(db: *mut Sqlite3) -> *const c_char;
    fn sqlite3_free(ptr: *mut c_void);
    fn sqlite3_exec(
        db: *mut Sqlite3,
        sql: *const c_char,
        callback: Option<unsafe extern "C" fn(*mut c_void, c_int, *mut *mut c_char, *mut *mut c_char) -> c_int>,
        arg: *mut c_void,
        errmsg: *mut *mut c_char,
    ) -> c_int;
    fn sqlite3_prepare_v2(
        db: *mut Sqlite3,
        z_sql: *const c_char,
        n_byte: c_int,
        pp_stmt: *mut *mut Sqlite3Stmt,
        pz_tail: *mut *const c_char,
    ) -> c_int;
    fn sqlite3_finalize(stmt: *mut Sqlite3Stmt) -> c_int;
    fn sqlite3_step(stmt: *mut Sqlite3Stmt) -> c_int;
    fn sqlite3_changes(db: *mut Sqlite3) -> c_int;
    fn sqlite3_last_insert_rowid(db: *mut Sqlite3) -> i64;
    fn sqlite3_bind_text(
        stmt: *mut Sqlite3Stmt,
        idx: c_int,
        val: *const c_char,
        n: c_int,
        destructor: SqliteDestructor,
    ) -> c_int;
    fn sqlite3_bind_int64(stmt: *mut Sqlite3Stmt, idx: c_int, val: i64) -> c_int;
    fn sqlite3_bind_null(stmt: *mut Sqlite3Stmt, idx: c_int) -> c_int;
    fn sqlite3_column_int64(stmt: *mut Sqlite3Stmt, col: c_int) -> i64;
    fn sqlite3_column_double(stmt: *mut Sqlite3Stmt, col: c_int) -> f64;
    fn sqlite3_column_text(stmt: *mut Sqlite3Stmt, col: c_int) -> *const u8;
    fn sqlite3_column_bytes(stmt: *mut Sqlite3Stmt, col: c_int) -> c_int;
    fn sqlite3_column_type(stmt: *mut Sqlite3Stmt, col: c_int) -> c_int;
}

const SQLITE_NULL: c_int = 5;

pub(crate) struct SqliteConn {
    raw: *mut Sqlite3,
}

// SAFETY: Opened with SQLITE_OPEN_FULLMUTEX and always guarded by a Rust `Mutex`.
unsafe impl Send for SqliteConn {}

impl Drop for SqliteConn {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe {
                let _ = sqlite3_close(self.raw);
            }
            self.raw = ptr::null_mut();
        }
    }
}

impl SqliteConn {
    pub(crate) fn open(path: Option<&Path>) -> Result<Self, String> {
        let target = match path {
            Some(p) => p.to_string_lossy().into_owned(),
            None => ":memory:".to_string(),
        };
        let c_target = CString::new(target.as_bytes())
            .map_err(|e| format!("invalid sqlite path: {e}"))?;
        let mut raw: *mut Sqlite3 = ptr::null_mut();
        let rc = unsafe {
            sqlite3_open_v2(
                c_target.as_ptr(),
                &mut raw,
                SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                ptr::null(),
            )
        };
        if rc != SQLITE_OK {
            let msg = if raw.is_null() {
                format!("sqlite3_open_v2 failed with code {rc}")
            } else {
                let s = unsafe { c_errmsg(raw) };
                unsafe {
                    let _ = sqlite3_close(raw);
                }
                s
            };
            return Err(format!("open memory db '{target}': {msg}"));
        }
        unsafe {
            let _ = sqlite3_busy_timeout(raw, 5_000);
        }
        Ok(Self { raw })
    }

    fn errmsg(&self) -> String {
        unsafe { c_errmsg(self.raw) }
    }

    pub(crate) fn exec_batch(&self, sql: &str) -> Result<(), String> {
        let c_sql = CString::new(sql.as_bytes()).map_err(|e| format!("nul in sql: {e}"))?;
        let mut err_ptr: *mut c_char = ptr::null_mut();
        let rc = unsafe { sqlite3_exec(self.raw, c_sql.as_ptr(), None, ptr::null_mut(), &mut err_ptr) };
        if rc != SQLITE_OK {
            let msg = if !err_ptr.is_null() {
                let s = unsafe { CStr::from_ptr(err_ptr).to_string_lossy().into_owned() };
                unsafe { sqlite3_free(err_ptr as *mut c_void) };
                s
            } else {
                self.errmsg()
            };
            return Err(format!("sqlite exec failed ({rc}): {msg}"));
        }
        Ok(())
    }

    pub(crate) fn prepare(&self, sql: &str) -> Result<SqliteStmt<'_>, String> {
        let bytes = sql.as_bytes();
        let mut raw: *mut Sqlite3Stmt = ptr::null_mut();
        let rc = unsafe {
            sqlite3_prepare_v2(
                self.raw,
                bytes.as_ptr() as *const c_char,
                bytes.len() as c_int,
                &mut raw,
                ptr::null_mut(),
            )
        };
        if rc != SQLITE_OK || raw.is_null() {
            return Err(format!("sqlite prepare failed ({rc}): {}", self.errmsg()));
        }
        Ok(SqliteStmt { raw, conn: self })
    }

    pub(crate) fn query_i64(&self, sql: &str) -> Result<i64, String> {
        let stmt = self.prepare(sql)?;
        match stmt.step()? {
            true => Ok(stmt.col_i64(0)),
            false => Ok(0),
        }
    }

    fn last_insert_rowid(&self) -> i64 {
        unsafe { sqlite3_last_insert_rowid(self.raw) }
    }

    fn changes(&self) -> usize {
        let n = unsafe { sqlite3_changes(self.raw) };
        n.max(0) as usize
    }
}

unsafe fn c_errmsg(db: *mut Sqlite3) -> String {
    let p = sqlite3_errmsg(db);
    if p.is_null() {
        "unknown sqlite error".to_string()
    } else {
        CStr::from_ptr(p).to_string_lossy().into_owned()
    }
}

pub(crate) struct SqliteStmt<'a> {
    raw: *mut Sqlite3Stmt,
    conn: &'a SqliteConn,
}

impl Drop for SqliteStmt<'_> {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe {
                let _ = sqlite3_finalize(self.raw);
            }
            self.raw = ptr::null_mut();
        }
    }
}

impl SqliteStmt<'_> {
    pub(crate) fn bind_text(&self, idx: c_int, val: &str) -> Result<(), String> {
        let bytes = val.as_bytes();
        let rc = unsafe {
            sqlite3_bind_text(
                self.raw,
                idx,
                bytes.as_ptr() as *const c_char,
                bytes.len() as c_int,
                sqlite_transient(),
            )
        };
        if rc != SQLITE_OK {
            return Err(format!("sqlite bind_text({idx}) failed ({rc}): {}", self.conn.errmsg()));
        }
        Ok(())
    }

    fn bind_i64(&self, idx: c_int, val: i64) -> Result<(), String> {
        let rc = unsafe { sqlite3_bind_int64(self.raw, idx, val) };
        if rc != SQLITE_OK {
            return Err(format!("sqlite bind_i64({idx}) failed ({rc}): {}", self.conn.errmsg()));
        }
        Ok(())
    }

    fn bind_opt_i64(&self, idx: c_int, val: Option<i64>) -> Result<(), String> {
        match val {
            Some(v) => self.bind_i64(idx, v),
            None => {
                let rc = unsafe { sqlite3_bind_null(self.raw, idx) };
                if rc != SQLITE_OK {
                    return Err(format!("sqlite bind_null({idx}) failed ({rc}): {}", self.conn.errmsg()));
                }
                Ok(())
            }
        }
    }

    /// Advances the statement. Returns `Ok(true)` on `SQLITE_ROW`, `Ok(false)` on `SQLITE_DONE`.
    pub(crate) fn step(&self) -> Result<bool, String> {
        let rc = unsafe { sqlite3_step(self.raw) };
        match rc {
            SQLITE_ROW => Ok(true),
            SQLITE_DONE => Ok(false),
            _ => Err(format!("sqlite step failed ({rc}): {}", self.conn.errmsg())),
        }
    }

    fn col_i64(&self, col: c_int) -> i64 {
        unsafe { sqlite3_column_int64(self.raw, col) }
    }

    fn col_opt_i64(&self, col: c_int) -> Option<i64> {
        if unsafe { sqlite3_column_type(self.raw, col) } == SQLITE_NULL {
            None
        } else {
            Some(self.col_i64(col))
        }
    }

    fn col_f64(&self, col: c_int) -> f64 {
        unsafe { sqlite3_column_double(self.raw, col) }
    }

    pub(crate) fn col_string(&self, col: c_int) -> String {
        let ptr = unsafe { sqlite3_column_text(self.raw, col) };
        if ptr.is_null() {
            return String::new();
        }
        let len = unsafe { sqlite3_column_bytes(self.raw, col) }.max(0) as usize;
        let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
        String::from_utf8_lossy(slice).into_owned()
    }
}

// ---------------------------------------------------------------------------
// Public data types
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScreenFactInput {
    #[serde(default = "default_session_id")]
    pub session_id: String,
    #[serde(default)]
    pub app_name: String,
    #[serde(default)]
    pub window_title: String,
    #[serde(alias = "text", alias = "fact")]
    pub fact_text: String,
    #[serde(default)]
    pub frame_hash: String,
    #[serde(default)]
    pub captured_at_ms: u64,
    #[serde(default = "default_settle_delay_ms")]
    pub settle_delay_ms: u64,
    #[serde(default)]
    pub wal_seq: u64,
    #[serde(default)]
    pub supersedes_id: Option<i64>,
    #[serde(default)]
    pub quiet_turn: bool,
}

fn default_session_id() -> String {
    "default".to_string()
}

fn default_settle_delay_ms() -> u64 {
    DEFAULT_SCREEN_FACT_SETTLE_DELAY_MS
}

impl ScreenFactInput {
    pub fn new(
        session_id: impl Into<String>,
        app_name: impl Into<String>,
        window_title: impl Into<String>,
        fact_text: impl Into<String>,
        frame_hash: impl Into<String>,
        captured_at_ms: u64,
        wal_seq: u64,
    ) -> Self {
        Self {
            session_id: session_id.into(),
            app_name: app_name.into(),
            window_title: window_title.into(),
            fact_text: fact_text.into(),
            frame_hash: frame_hash.into(),
            captured_at_ms,
            settle_delay_ms: DEFAULT_SCREEN_FACT_SETTLE_DELAY_MS,
            wal_seq,
            supersedes_id: None,
            quiet_turn: false,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum ScreenFactRecordOutcome {
    Stored { id: i64 },
    SkippedDuplicateFrame,
    BlockedSensitiveApp { reason: String },
    SkippedDisabled { reason: String },
    SkippedEmpty,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ScreenFactRow {
    pub id: i64,
    pub session_id: String,
    pub app_name: String,
    pub window_title: String,
    pub fact_text: String,
    pub frame_hash: String,
    pub captured_at_ms: u64,
    pub settle_delay_ms: u64,
    pub wal_seq: u64,
    pub supersedes_id: Option<i64>,
    pub active: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ScreenFactHit {
    pub id: i64,
    pub session_id: String,
    pub app_name: String,
    pub window_title: String,
    pub fact_text: String,
    pub frame_hash: String,
    pub captured_at_ms: u64,
    pub wal_seq: u64,
    pub active: bool,
    pub query_match_count: usize,
    pub bm25_score: f64,
    pub combined_score: f64,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
pub struct AutoDreamReport {
    pub scanned: usize,
    pub consolidated: usize,
    pub active_remaining: usize,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
pub struct MemoryPrivacyPrefs {
    pub long_horizon_fts5_enabled: bool,
    pub remember_quiet_turns: bool,
}

impl Default for MemoryPrivacyPrefs {
    fn default() -> Self {
        Self {
            long_horizon_fts5_enabled: true,
            remember_quiet_turns: false,
        }
    }
}

// ---------------------------------------------------------------------------
// Safety helpers: sensitive-app blocklist + redact-before-truncate
// ---------------------------------------------------------------------------

/// Fail-closed check refusing storage of screen facts from sensitive/password/keychain/banking apps.
pub fn is_sensitive_screen_app(
    app_name: &str,
    window_title: &str,
    extra_deny_list: &[String],
) -> Option<String> {
    let app_low = app_name.to_ascii_lowercase();
    let win_low = window_title.to_ascii_lowercase();
    for entry in DEFAULT_SENSITIVE_APP_DENY_LIST {
        if app_low.contains(entry) || win_low.contains(entry) {
            return Some(format!("blocked sensitive app/window matching '{entry}'"));
        }
    }
    for raw in extra_deny_list {
        let entry = raw.trim().to_ascii_lowercase();
        if !entry.is_empty() && (app_low.contains(&entry) || win_low.contains(&entry)) {
            return Some(format!("blocked sensitive app/window matching '{entry}'"));
        }
    }
    None
}

/// Redact common API keys, Bearer tokens, JWTs, AWS/GitHub/Slack tokens, and inline KV secrets.
pub fn redact_secrets(input: &str) -> String {
    if input.is_empty() {
        return String::new();
    }
    let mut out = String::with_capacity(input.len());
    let chars: Vec<char> = input.chars().collect();
    let n = chars.len();
    let mut i = 0;

    while i < n {
        if matches_ascii_ci(&chars, i, "bearer ") {
            let start_tok = i + 7;
            let mut end_tok = start_tok;
            while end_tok < n && is_token_char(chars[end_tok]) {
                end_tok += 1;
            }
            if end_tok > start_tok + 6 {
                out.push_str("Bearer [REDACTED]");
                i = end_tok;
                continue;
            }
        }

        let at_boundary = i == 0 || !is_ident_char(chars[i - 1]);
        if at_boundary {
            const PREFIXES: &[(&str, usize)] = &[
                ("sk-proj-", 10),
                ("sk-ant-", 10),
                ("sk-live-", 10),
                ("sk-test-", 10),
                ("sk-", 16),
                ("ghp_", 16),
                ("gho_", 16),
                ("ghu_", 16),
                ("github_pat_", 16),
                ("xoxb-", 12),
                ("xoxp-", 12),
                ("xoxa-", 12),
                ("AKIA", 16),
                ("AIza", 20),
                ("eyJ", 24),
            ];
            let mut matched_prefix = false;
            for (pfx, min_total) in PREFIXES {
                if matches_exact(&chars, i, pfx) {
                    let mut end = i + pfx.len();
                    while end < n && is_token_char(chars[end]) {
                        end += 1;
                    }
                    if end - i >= *min_total {
                        out.push_str("[REDACTED]");
                        i = end;
                        matched_prefix = true;
                        break;
                    }
                }
            }
            if matched_prefix {
                continue;
            }

            const KV_KEYS: &[&str] = &[
                "api_key",
                "apikey",
                "access_token",
                "auth_token",
                "secret_key",
                "client_secret",
                "password",
                "passwd",
            ];
            let mut matched_kv = false;
            for key in KV_KEYS {
                if matches_ascii_ci(&chars, i, key) {
                    let mut j = i + key.len();
                    if j < n && (chars[j] == '"' || chars[j] == '\'') {
                        j += 1;
                    }
                    while j < n && chars[j] == ' ' {
                        j += 1;
                    }
                    if j < n && (chars[j] == '=' || chars[j] == ':') {
                        let mut k = j + 1;
                        while k < n && chars[k] == ' ' {
                            k += 1;
                        }
                        let val_quote = if k < n && (chars[k] == '"' || chars[k] == '\'') {
                            let q = chars[k];
                            k += 1;
                            Some(q)
                        } else {
                            None
                        };
                        let val_start = k;
                        while k < n {
                            let c = chars[k];
                            if let Some(q) = val_quote {
                                if c == q {
                                    break;
                                }
                            } else if c.is_whitespace() || matches!(c, ',' | ';' | '&' | ')' | '}')
                            {
                                break;
                            }
                            k += 1;
                        }
                        if k > val_start {
                            for ch in &chars[i..val_start] {
                                out.push(*ch);
                            }
                            out.push_str("[REDACTED]");
                            if let Some(q) = val_quote {
                                if k < n && chars[k] == q {
                                    out.push(q);
                                    k += 1;
                                }
                            }
                            i = k;
                            matched_kv = true;
                            break;
                        }
                    }
                }
            }
            if matched_kv {
                continue;
            }
        }

        out.push(chars[i]);
        i += 1;
    }
    out
}

/// Redact secrets FIRST, then trim whitespace and slice to at most `limit` characters.
pub fn redact_before_truncate(text: &str, limit: usize) -> String {
    let redacted = redact_secrets(text);
    let trimmed = redacted.trim();
    if trimmed.chars().count() <= limit {
        trimmed.to_string()
    } else if limit <= 1 {
        trimmed.chars().take(limit).collect()
    } else {
        let mut s: String = trimmed.chars().take(limit - 1).collect();
        s.push('…');
        s
    }
}

fn is_token_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.' | '+' | '/' | '=')
}

fn is_ident_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_'
}

fn matches_exact(chars: &[char], idx: usize, needle: &str) -> bool {
    needle
        .chars()
        .enumerate()
        .all(|(off, nc)| chars.get(idx + off).copied() == Some(nc))
}

fn matches_ascii_ci(chars: &[char], idx: usize, needle: &str) -> bool {
    needle
        .chars()
        .enumerate()
        .all(|(off, nc)| chars.get(idx + off).map(|c| c.eq_ignore_ascii_case(&nc)) == Some(true))
}

fn now_epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

// ---------------------------------------------------------------------------
// MemoryStore — pure-Rust SQLite FTS5 `screen_facts` + Auto-Dream
// ---------------------------------------------------------------------------

pub struct MemoryStore {
    db_path: Option<PathBuf>,
    settings_path: Option<PathBuf>,
    conn: Mutex<SqliteConn>,
    extra_deny_apps: Mutex<Vec<String>>,
}

impl MemoryStore {
    /// Open store rooted at `data_dir` (`<data_dir>/memory-fts.sqlite3` + `<data_dir>/capabilities-settings.json`).
    pub fn open_in_dir(data_dir: &Path) -> Result<Self, String> {
        let db_path = data_dir.join(DEFAULT_MEMORY_DB_FILENAME);
        let settings_path = data_dir.join(DEFAULT_CAPABILITIES_SETTINGS_FILENAME);
        Self::open_with_paths(Some(db_path), Some(settings_path))
    }

    /// Open pure in-memory SQLite FTS5 store (for isolated unit tests).
    pub fn open_in_memory() -> Result<Self, String> {
        Self::open_with_paths(None, None)
    }

    pub fn open_with_paths(
        db_path: Option<PathBuf>,
        settings_path: Option<PathBuf>,
    ) -> Result<Self, String> {
        if let Some(ref p) = db_path {
            if let Some(parent) = p.parent() {
                if !parent.as_os_str().is_empty() {
                    let _ = fs::create_dir_all(parent);
                }
            }
        }
        let conn = SqliteConn::open(db_path.as_deref())?;
        if db_path.is_some() {
            let _ = conn.exec_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;");
        }
        conn.exec_batch(
            "CREATE TABLE IF NOT EXISTS screen_facts (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id TEXT NOT NULL,
                app_name TEXT NOT NULL,
                window_title TEXT NOT NULL,
                fact_text TEXT NOT NULL,
                frame_hash TEXT NOT NULL,
                captured_at_ms INTEGER NOT NULL,
                settle_delay_ms INTEGER NOT NULL DEFAULT 500,
                wal_seq INTEGER NOT NULL,
                supersedes_id INTEGER,
                active INTEGER NOT NULL DEFAULT 1
            );
            CREATE INDEX IF NOT EXISTS idx_screen_facts_session_app_hash
                ON screen_facts(session_id, app_name, frame_hash);
            CREATE INDEX IF NOT EXISTS idx_screen_facts_active_app
                ON screen_facts(active, app_name);
            CREATE VIRTUAL TABLE IF NOT EXISTS screen_facts_fts USING fts5(
                app_name,
                window_title,
                fact_text,
                session_id,
                content='screen_facts',
                content_rowid='id',
                tokenize='porter unicode61'
            );
            CREATE TRIGGER IF NOT EXISTS screen_facts_ai AFTER INSERT ON screen_facts BEGIN
                INSERT INTO screen_facts_fts(rowid, app_name, window_title, fact_text, session_id)
                VALUES (new.id, new.app_name, new.window_title, new.fact_text, new.session_id);
            END;
            CREATE TRIGGER IF NOT EXISTS screen_facts_ad AFTER DELETE ON screen_facts BEGIN
                INSERT INTO screen_facts_fts(screen_facts_fts, rowid, app_name, window_title, fact_text, session_id)
                VALUES('delete', old.id, old.app_name, old.window_title, old.fact_text, old.session_id);
            END;
            CREATE TRIGGER IF NOT EXISTS screen_facts_au AFTER UPDATE OF app_name, window_title, fact_text, session_id ON screen_facts BEGIN
                INSERT INTO screen_facts_fts(screen_facts_fts, rowid, app_name, window_title, fact_text, session_id)
                VALUES('delete', old.id, old.app_name, old.window_title, old.fact_text, old.session_id);
                INSERT INTO screen_facts_fts(rowid, app_name, window_title, fact_text, session_id)
                VALUES (new.id, new.app_name, new.window_title, new.fact_text, new.session_id);
            END;",
        )?;
        Ok(Self {
            db_path,
            settings_path,
            conn: Mutex::new(conn),
            extra_deny_apps: Mutex::new(Vec::new()),
        })
    }

    pub fn db_path(&self) -> Option<&Path> {
        self.db_path.as_deref()
    }

    pub fn settings_path(&self) -> Option<&Path> {
        self.settings_path.as_deref()
    }

    /// Read live privacy toggles from `capabilities-settings.json` (defaults: long-term memory ON, quiet turns OFF).
    pub fn privacy_prefs(&self) -> MemoryPrivacyPrefs {
        let Some(ref path) = self.settings_path else {
            return MemoryPrivacyPrefs::default();
        };
        let Ok(raw) = fs::read_to_string(path) else {
            return MemoryPrivacyPrefs::default();
        };
        let Ok(val) = serde_json::from_str::<Value>(&raw) else {
            return MemoryPrivacyPrefs::default();
        };
        let mut prefs = MemoryPrivacyPrefs::default();
        if let Some(b) = val.get("long_horizon_fts5_enabled").and_then(|v| v.as_bool()) {
            prefs.long_horizon_fts5_enabled = b;
        }
        if let Some(b) = val.get("remember_quiet_turns").and_then(|v| v.as_bool()) {
            prefs.remember_quiet_turns = b;
        }
        prefs
    }

    pub fn set_extra_sensitive_apps(&self, deny_list: Vec<String>) {
        if let Ok(mut g) = self.extra_deny_apps.lock() {
            *g = deny_list;
        }
    }

    /// Record a `screen_fact` with privacy-pref check, fail-closed sensitive-app blocklist,
    /// redact-before-truncate secret scrubbing, and `(session_id, app_name, frame_hash)` dedup.
    pub fn record_screen_fact(
        &self,
        input: &ScreenFactInput,
    ) -> Result<ScreenFactRecordOutcome, String> {
        let prefs = self.privacy_prefs();
        if !prefs.long_horizon_fts5_enabled {
            return Ok(ScreenFactRecordOutcome::SkippedDisabled {
                reason: "long_horizon_fts5_enabled is false".to_string(),
            });
        }
        if input.quiet_turn && !prefs.remember_quiet_turns {
            return Ok(ScreenFactRecordOutcome::SkippedDisabled {
                reason: "remember_quiet_turns is false".to_string(),
            });
        }

        let extra_deny = self
            .extra_deny_apps
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        if let Some(reason) =
            is_sensitive_screen_app(&input.app_name, &input.window_title, &extra_deny)
        {
            return Ok(ScreenFactRecordOutcome::BlockedSensitiveApp { reason });
        }

        let safe_fact = redact_before_truncate(&input.fact_text, DEFAULT_SCREEN_FACT_MAX_CHARS);
        if safe_fact.trim().is_empty() {
            return Ok(ScreenFactRecordOutcome::SkippedEmpty);
        }
        let safe_app = redact_before_truncate(&input.app_name, 120);
        let safe_window = redact_before_truncate(&input.window_title, 240);
        let clean_session = {
            let s = input.session_id.trim();
            if s.is_empty() { "default" } else { s }
        };
        let clean_hash = input.frame_hash.trim();
        let captured_at_ms = if input.captured_at_ms == 0 {
            now_epoch_ms()
        } else {
            input.captured_at_ms
        };

        let conn = self
            .conn
            .lock()
            .map_err(|_| "memory db lock poisoned".to_string())?;

        if !clean_hash.is_empty() {
            let stmt = conn.prepare(
                "SELECT 1 FROM screen_facts
                 WHERE session_id = ?1 AND LOWER(app_name) = LOWER(?2) AND frame_hash = ?3
                 LIMIT 1",
            )?;
            stmt.bind_text(1, clean_session)?;
            stmt.bind_text(2, &safe_app)?;
            stmt.bind_text(3, clean_hash)?;
            if stmt.step()? {
                return Ok(ScreenFactRecordOutcome::SkippedDuplicateFrame);
            }
        }

        let stmt = conn.prepare(
            "INSERT INTO screen_facts
             (session_id, app_name, window_title, fact_text, frame_hash, captured_at_ms, settle_delay_ms, wal_seq, supersedes_id, active)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 1)",
        )?;
        stmt.bind_text(1, clean_session)?;
        stmt.bind_text(2, &safe_app)?;
        stmt.bind_text(3, &safe_window)?;
        stmt.bind_text(4, &safe_fact)?;
        stmt.bind_text(5, clean_hash)?;
        stmt.bind_i64(6, captured_at_ms as i64)?;
        stmt.bind_i64(7, input.settle_delay_ms as i64)?;
        stmt.bind_i64(8, input.wal_seq as i64)?;
        stmt.bind_opt_i64(9, input.supersedes_id)?;
        stmt.step()?;

        Ok(ScreenFactRecordOutcome::Stored {
            id: conn.last_insert_rowid(),
        })
    }

    pub fn screen_fact_count(&self, active_only: bool) -> usize {
        let sql = if active_only {
            "SELECT COUNT(*) FROM screen_facts WHERE active = 1"
        } else {
            "SELECT COUNT(*) FROM screen_facts"
        };
        self.conn
            .lock()
            .ok()
            .and_then(|c| c.query_i64(sql).ok())
            .unwrap_or(0)
            .max(0) as usize
    }

    pub fn get_screen_fact(&self, id: i64) -> Option<ScreenFactRow> {
        let conn = self.conn.lock().ok()?;
        let stmt = conn
            .prepare(
                "SELECT id, session_id, app_name, window_title, fact_text, frame_hash,
                        captured_at_ms, settle_delay_ms, wal_seq, supersedes_id, active
                 FROM screen_facts WHERE id = ?1",
            )
            .ok()?;
        stmt.bind_i64(1, id).ok()?;
        if !stmt.step().ok()? {
            return None;
        }
        Some(ScreenFactRow {
            id: stmt.col_i64(0),
            session_id: stmt.col_string(1),
            app_name: stmt.col_string(2),
            window_title: stmt.col_string(3),
            fact_text: stmt.col_string(4),
            frame_hash: stmt.col_string(5),
            captured_at_ms: stmt.col_i64(6).max(0) as u64,
            settle_delay_ms: stmt.col_i64(7).max(0) as u64,
            wal_seq: stmt.col_i64(8).max(0) as u64,
            supersedes_id: stmt.col_opt_i64(9),
            active: stmt.col_i64(10) != 0,
        })
    }

    /// List recent stored `screen_facts` when no search query is supplied.
    pub fn list_recent(&self, limit: usize, include_inactive: bool) -> Vec<ScreenFactHit> {
        if limit == 0 {
            return Vec::new();
        }
        let lim = limit.clamp(1, 200) as i64;
        let sql = if include_inactive {
            "SELECT id, session_id, app_name, window_title, fact_text, frame_hash,
                    captured_at_ms, wal_seq, active
             FROM screen_facts
             ORDER BY captured_at_ms DESC, wal_seq DESC, id DESC
             LIMIT ?1"
        } else {
            "SELECT id, session_id, app_name, window_title, fact_text, frame_hash,
                    captured_at_ms, wal_seq, active
             FROM screen_facts
             WHERE active = 1
             ORDER BY captured_at_ms DESC, wal_seq DESC, id DESC
             LIMIT ?1"
        };
        let Ok(conn) = self.conn.lock() else {
            return Vec::new();
        };
        let Ok(stmt) = conn.prepare(sql) else {
            return Vec::new();
        };
        if stmt.bind_i64(1, lim).is_err() {
            return Vec::new();
        }
        let mut out = Vec::new();
        while let Ok(true) = stmt.step() {
            out.push(ScreenFactHit {
                id: stmt.col_i64(0),
                session_id: stmt.col_string(1),
                app_name: stmt.col_string(2),
                window_title: stmt.col_string(3),
                fact_text: stmt.col_string(4),
                frame_hash: stmt.col_string(5),
                captured_at_ms: stmt.col_i64(6).max(0) as u64,
                wal_seq: stmt.col_i64(7).max(0) as u64,
                active: stmt.col_i64(8) != 0,
                query_match_count: 0,
                bm25_score: 0.0,
                combined_score: 0.0,
            });
        }
        out
    }

    /// Multi-query BM25 search across active `screen_facts` (`active = 1` by default).
    pub fn search_facts(&self, query: &str, limit: usize, include_inactive: bool) -> Vec<ScreenFactHit> {
        if limit == 0 {
            return Vec::new();
        }
        if query.trim().is_empty() {
            return self.list_recent(limit, include_inactive);
        }
        let tokens = extract_distinctive_tokens(query, 12);
        if tokens.is_empty() {
            return Vec::new();
        }

        let mut subqueries = Vec::with_capacity(1 + MULTI_QUERY_MAX_TOKENS);
        let full_fts = tokens
            .iter()
            .map(|t| format!("\"{t}\""))
            .collect::<Vec<_>>()
            .join(" OR ");
        if !full_fts.is_empty() {
            subqueries.push(full_fts);
        }
        if tokens.len() > 1 {
            for tok in tokens.iter().take(MULTI_QUERY_MAX_TOKENS) {
                subqueries.push(format!("\"{tok}\""));
            }
        }

        let per_query_lim = (limit.saturating_mul(3)).clamp(6, 64) as i64;
        let sql = if include_inactive {
            "SELECT sf.id, sf.session_id, sf.app_name, sf.window_title, sf.fact_text,
                    sf.frame_hash, sf.captured_at_ms, sf.wal_seq, sf.active, -bm25(screen_facts_fts) AS score
             FROM screen_facts_fts
             JOIN screen_facts sf ON sf.id = screen_facts_fts.rowid
             WHERE screen_facts_fts MATCH ?1
             ORDER BY bm25(screen_facts_fts) ASC
             LIMIT ?2"
        } else {
            "SELECT sf.id, sf.session_id, sf.app_name, sf.window_title, sf.fact_text,
                    sf.frame_hash, sf.captured_at_ms, sf.wal_seq, sf.active, -bm25(screen_facts_fts) AS score
             FROM screen_facts_fts
             JOIN screen_facts sf ON sf.id = screen_facts_fts.rowid
             WHERE screen_facts_fts MATCH ?1 AND sf.active = 1
             ORDER BY bm25(screen_facts_fts) ASC
             LIMIT ?2"
        };

        let Ok(conn) = self.conn.lock() else {
            return Vec::new();
        };
        let mut merged: HashMap<i64, ScreenFactHit> = HashMap::new();
        for sq in &subqueries {
            let Ok(stmt) = conn.prepare(sql) else {
                continue;
            };
            if stmt.bind_text(1, sq).is_err() || stmt.bind_i64(2, per_query_lim).is_err() {
                continue;
            }
            while let Ok(true) = stmt.step() {
                let id = stmt.col_i64(0);
                let score = stmt.col_f64(9).max(0.0);
                if let Some(existing) = merged.get_mut(&id) {
                    existing.query_match_count += 1;
                    if score > existing.bm25_score {
                        existing.bm25_score = score;
                    }
                } else {
                    merged.insert(
                        id,
                        ScreenFactHit {
                            id,
                            session_id: stmt.col_string(1),
                            app_name: stmt.col_string(2),
                            window_title: stmt.col_string(3),
                            fact_text: stmt.col_string(4),
                            frame_hash: stmt.col_string(5),
                            captured_at_ms: stmt.col_i64(6).max(0) as u64,
                            wal_seq: stmt.col_i64(7).max(0) as u64,
                            active: stmt.col_i64(8) != 0,
                            query_match_count: 1,
                            bm25_score: score,
                            combined_score: 0.0,
                        },
                    );
                }
            }
        }

        let mut ranked: Vec<ScreenFactHit> = merged
            .into_values()
            .map(|mut h| {
                h.combined_score = (h.query_match_count as f64) * 10.0 + h.bm25_score;
                h
            })
            .collect();
        ranked.sort_by(|a, b| {
            b.combined_score
                .partial_cmp(&a.combined_score)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then_with(|| b.captured_at_ms.cmp(&a.captured_at_ms))
                .then_with(|| b.id.cmp(&a.id))
        });
        ranked.truncate(limit.clamp(1, 200));
        ranked
    }

    /// Pure-SQLite transactional Auto-Dream consolidation & deduplication.
    /// Marks older exact duplicates, same-subject updates, and near-duplicate (>=0.70 Jaccard)
    /// rows inside the same `(app_name, window_title)` as `active = 0, supersedes_id = newer_id`.
    pub fn auto_dream(&self) -> Result<AutoDreamReport, String> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| "memory db lock poisoned".to_string())?;
        conn.exec_batch("BEGIN IMMEDIATE;")?;
        let res = (|| -> Result<AutoDreamReport, String> {
            let mut active_rows: Vec<(i64, String, String, String)> = Vec::new();
            {
                let stmt = conn.prepare(
                    "SELECT id, app_name, window_title, fact_text
                     FROM screen_facts
                     WHERE active = 1
                     ORDER BY captured_at_ms DESC, wal_seq DESC, id DESC",
                )?;
                while stmt.step()? {
                    active_rows.push((
                        stmt.col_i64(0),
                        stmt.col_string(1),
                        stmt.col_string(2),
                        stmt.col_string(3),
                    ));
                }
            }

            let scanned = active_rows.len();
            let mut kept_by_exact: HashMap<(String, String), i64> = HashMap::new();
            let mut kept_by_subject: HashMap<(String, String), i64> = HashMap::new();
            let mut kept_tokens_by_window: HashMap<(String, String), Vec<(i64, HashSet<String>)>> =
                HashMap::new();
            let mut to_supersede: Vec<(i64, i64)> = Vec::new();

            for (id, app_name, window_title, fact_text) in active_rows {
                let norm_app = normalize_key_text(&app_name);
                let norm_win = normalize_key_text(&window_title);
                let norm_fact = normalize_key_text(&fact_text);
                let subject_key = extract_normalized_subject_key(&fact_text);
                let token_set: HashSet<String> =
                    extract_distinctive_tokens(&fact_text, 24).into_iter().collect();

                let mut superseded_by: Option<i64> = None;
                if let Some(&newer_id) = kept_by_exact.get(&(norm_app.clone(), norm_fact.clone())) {
                    superseded_by = Some(newer_id);
                } else if let Some(ref subj) = subject_key {
                    if let Some(&newer_id) = kept_by_subject.get(&(norm_app.clone(), subj.clone()))
                    {
                        superseded_by = Some(newer_id);
                    }
                }
                if superseded_by.is_none() && token_set.len() >= 2 {
                    if let Some(candidates) =
                        kept_tokens_by_window.get(&(norm_app.clone(), norm_win.clone()))
                    {
                        for (cand_id, cand_tokens) in candidates {
                            if is_near_duplicate_tokens(&token_set, cand_tokens) {
                                superseded_by = Some(*cand_id);
                                break;
                            }
                        }
                    }
                }

                if let Some(newer_id) = superseded_by {
                    to_supersede.push((id, newer_id));
                } else {
                    kept_by_exact.insert((norm_app.clone(), norm_fact), id);
                    if let Some(subj) = subject_key {
                        kept_by_subject.insert((norm_app.clone(), subj), id);
                    }
                    if token_set.len() >= 2 {
                        kept_tokens_by_window
                            .entry((norm_app, norm_win))
                            .or_default()
                            .push((id, token_set));
                    }
                }
            }

            let consolidated = to_supersede.len();
            for (older_id, newer_id) in to_supersede {
                let stmt = conn.prepare(
                    "UPDATE screen_facts SET active = 0, supersedes_id = ?1 WHERE id = ?2",
                )?;
                stmt.bind_i64(1, newer_id)?;
                stmt.bind_i64(2, older_id)?;
                stmt.step()?;
            }

            let active_remaining = conn
                .query_i64("SELECT COUNT(*) FROM screen_facts WHERE active = 1")?
                .max(0) as usize;

            Ok(AutoDreamReport {
                scanned,
                consolidated,
                active_remaining,
            })
        })();

        match res {
            Ok(report) => {
                conn.exec_batch("COMMIT;")?;
                Ok(report)
            }
            Err(e) => {
                let _ = conn.exec_batch("ROLLBACK;");
                Err(e)
            }
        }
    }

    /// Delete all stored `screen_facts` (triggers clean `screen_facts_fts`). Returns cleared row count.
    pub fn clear(&self) -> Result<usize, String> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| "memory db lock poisoned".to_string())?;
        conn.exec_batch("DELETE FROM screen_facts;")?;
        Ok(conn.changes())
    }

    pub fn status_json(&self) -> Value {
        let prefs = self.privacy_prefs();
        json!({
            "db_path": self.db_path.as_ref().map(|p| p.display().to_string()),
            "long_horizon_fts5_enabled": prefs.long_horizon_fts5_enabled,
            "remember_quiet_turns": prefs.remember_quiet_turns,
            "active_count": self.screen_fact_count(true),
            "total_count": self.screen_fact_count(false),
        })
    }
}

// ---------------------------------------------------------------------------
// Text / token helpers
// ---------------------------------------------------------------------------

fn extract_distinctive_tokens(raw: &str, max_tokens: usize) -> Vec<String> {
    let mut terms = Vec::new();
    let mut cur = String::new();
    for ch in raw.chars() {
        if ch.is_alphanumeric() || ch == '_' {
            for lc in ch.to_lowercase() {
                cur.push(lc);
            }
        } else if !cur.is_empty() {
            push_distinctive_token(&mut terms, std::mem::take(&mut cur));
            if terms.len() >= max_tokens {
                return terms;
            }
        }
    }
    if !cur.is_empty() && terms.len() < max_tokens {
        push_distinctive_token(&mut terms, cur);
    }
    terms
}

fn push_distinctive_token(terms: &mut Vec<String>, token: String) {
    if token.len() < 2 {
        return;
    }
    if RECALL_STOPWORDS.iter().any(|&sw| sw == token.as_str()) {
        return;
    }
    if !terms.contains(&token) {
        terms.push(token);
    }
}

fn normalize_key_text(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut prev_space = true;
    for ch in raw.chars() {
        if ch.is_alphanumeric() {
            for lc in ch.to_lowercase() {
                out.push(lc);
            }
            prev_space = false;
        } else if !prev_space {
            out.push(' ');
            prev_space = true;
        }
    }
    if out.ends_with(' ') {
        out.pop();
    }
    out
}

fn extract_normalized_subject_key(fact_text: &str) -> Option<String> {
    let trimmed = fact_text.trim();
    const SEPARATORS: &[&str] = &[
        ":",
        "=",
        "->",
        " changed to ",
        " updated to ",
        " set to ",
        " is ",
    ];
    let low = trimmed.to_ascii_lowercase();
    let mut best_pos: Option<usize> = None;
    for sep in SEPARATORS {
        let mut search_from = 0usize;
        while let Some(rel) = low[search_from..].find(sep) {
            let pos = search_from + rel;
            if *sep == ":" && low[pos..].starts_with("://") {
                search_from = pos + 3;
                continue;
            }
            if pos > 0 && best_pos.map_or(true, |b| pos < b) {
                best_pos = Some(pos);
            }
            break;
        }
    }
    let pos = best_pos?;
    let lhs = normalize_key_text(&trimmed[..pos]);
    let tok_count = lhs.split_whitespace().count();
    if (1..=6).contains(&tok_count) {
        Some(lhs)
    } else {
        None
    }
}

fn is_near_duplicate_tokens(a: &HashSet<String>, b: &HashSet<String>) -> bool {
    let intersection = a.intersection(b).count();
    if intersection < 2 {
        return false;
    }
    let union = a.union(b).count();
    union > 0 && (intersection as f64) / (union as f64) >= 0.70
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "xdive_mem_store_{tag}_{}_{}",
            std::process::id(),
            now_epoch_ms() % 1_000_000
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn insert_fts5_search_dedup_redaction_and_clear() {
        let dir = temp_dir("core");
        let store = MemoryStore::open_in_dir(&dir).unwrap();

        let id1 = match store
            .record_screen_fact(&ScreenFactInput::new(
                "s1",
                "Terminal",
                "build.sh",
                "Deployed xDive release with key sk-proj-1234567890abcdef and password=hunter2",
                "frame-aaa",
                1_000,
                1,
            ))
            .unwrap()
        {
            ScreenFactRecordOutcome::Stored { id } => id,
            other => panic!("expected Stored, got {other:?}"),
        };

        // Secret redaction happened BEFORE insert
        let row = store.get_screen_fact(id1).unwrap();
        assert!(!row.fact_text.contains("sk-proj-1234567890abcdef"));
        assert!(!row.fact_text.contains("hunter2"));
        assert!(row.fact_text.contains("[REDACTED]"));

        // Exact frame_hash dedup within same (session_id, app_name)
        let dup = store
            .record_screen_fact(&ScreenFactInput::new(
                "s1",
                "terminal",
                "build.sh",
                "Different text same frame hash",
                "frame-aaa",
                1_500,
                2,
            ))
            .unwrap();
        assert_eq!(dup, ScreenFactRecordOutcome::SkippedDuplicateFrame);
        assert_eq!(store.screen_fact_count(true), 1);

        // Second distinct fact
        let _id2 = store
            .record_screen_fact(&ScreenFactInput::new(
                "s1",
                "Safari",
                "Federer match notes",
                "Roger Federer backhand timing analysis for Ethös launch film",
                "frame-bbb",
                2_000,
                3,
            ))
            .unwrap();

        // Persistence check: reopen DB from disk
        drop(store);
        let reopened = MemoryStore::open_in_dir(&dir).unwrap();
        assert_eq!(reopened.screen_fact_count(true), 2);

        let hits = reopened.search_facts("Federer backhand", 5, false);
        assert_eq!(hits.len(), 1);
        assert!(hits[0].fact_text.contains("Federer"));

        // Empty query returns recent active rows
        let recent = reopened.search_facts("", 10, false);
        assert_eq!(recent.len(), 2);
        assert_eq!(recent[0].app_name, "Safari");

        // Clear removes all rows and FTS entries
        let cleared = reopened.clear().unwrap();
        assert_eq!(cleared, 2);
        assert_eq!(reopened.screen_fact_count(false), 0);
        assert!(reopened.search_facts("Federer", 5, true).is_empty());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn password_app_blocklist_and_privacy_prefs_fail_closed() {
        let dir = temp_dir("privacy");
        let settings_path = dir.join(DEFAULT_CAPABILITIES_SETTINGS_FILENAME);
        fs::write(
            &settings_path,
            r#"{"long_horizon_fts5_enabled": true, "remember_quiet_turns": false}"#,
        )
        .unwrap();
        let store = MemoryStore::open_in_dir(&dir).unwrap();

        for (app, title) in [
            ("1Password", "Vault"),
            ("Keychain Access", "login.keychain-db"),
            ("Safari", "Bitwarden Web Vault"),
            ("Chrome", "Chase Banking Login"),
            ("KeePassXC", "Work.kdbx"),
        ] {
            let outcome = store
                .record_screen_fact(&ScreenFactInput::new("s1", app, title, "secret", "h", 1, 1))
                .unwrap();
            assert!(
                matches!(outcome, ScreenFactRecordOutcome::BlockedSensitiveApp { .. }),
                "expected sensitive app block for {app} / {title}, got {outcome:?}"
            );
        }

        // Quiet turn blocked when remember_quiet_turns = false
        let mut quiet = ScreenFactInput::new("s1", "Notes", "Daily", "Quiet whisper", "q1", 10, 1);
        quiet.quiet_turn = true;
        assert!(matches!(
            store.record_screen_fact(&quiet).unwrap(),
            ScreenFactRecordOutcome::SkippedDisabled { .. }
        ));

        // Flip remember_quiet_turns = true -> quiet turn stored
        fs::write(
            &settings_path,
            r#"{"long_horizon_fts5_enabled": true, "remember_quiet_turns": true}"#,
        )
        .unwrap();
        assert!(matches!(
            store.record_screen_fact(&quiet).unwrap(),
            ScreenFactRecordOutcome::Stored { .. }
        ));

        // Flip long_horizon_fts5_enabled = false -> all inserts skipped
        fs::write(
            &settings_path,
            r#"{"long_horizon_fts5_enabled": false, "remember_quiet_turns": true}"#,
        )
        .unwrap();
        assert!(matches!(
            store
                .record_screen_fact(&ScreenFactInput::new("s1", "Notes", "Daily", "After off", "q2", 20, 2))
                .unwrap(),
            ScreenFactRecordOutcome::SkippedDisabled { .. }
        ));
        assert_eq!(store.screen_fact_count(false), 1);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn auto_dream_consolidates_exact_subject_and_near_duplicates() {
        let store = MemoryStore::open_in_memory().unwrap();

        let id_old_subj = match store
            .record_screen_fact(&ScreenFactInput::new(
                "s1",
                "Xcode",
                "Release",
                "Target build: v1.0.0",
                "h1",
                1_000,
                1,
            ))
            .unwrap()
        {
            ScreenFactRecordOutcome::Stored { id } => id,
            other => panic!("{other:?}"),
        };
        let id_new_subj = match store
            .record_screen_fact(&ScreenFactInput::new(
                "s1",
                "Xcode",
                "Release",
                "Target build: v1.1.0",
                "h2",
                2_000,
                2,
            ))
            .unwrap()
        {
            ScreenFactRecordOutcome::Stored { id } => id,
            other => panic!("{other:?}"),
        };
        let id_dup_exact = match store
            .record_screen_fact(&ScreenFactInput::new(
                "s1",
                "Xcode",
                "Release",
                "Target build: v1.1.0",
                "h3",
                1_500,
                3,
            ))
            .unwrap()
        {
            ScreenFactRecordOutcome::Stored { id } => id,
            other => panic!("{other:?}"),
        };
        let id_near_old = match store
            .record_screen_fact(&ScreenFactInput::new(
                "s1",
                "Browser",
                "Roadmap",
                "Ship Trillion X voice lexicon hot reload daemon milestone",
                "h4",
                3_000,
                4,
            ))
            .unwrap()
        {
            ScreenFactRecordOutcome::Stored { id } => id,
            other => panic!("{other:?}"),
        };
        let id_near_new = match store
            .record_screen_fact(&ScreenFactInput::new(
                "s1",
                "Browser",
                "Roadmap",
                "Ship Trillion X voice lexicon hot reload daemon milestone!",
                "h5",
                4_000,
                5,
            ))
            .unwrap()
        {
            ScreenFactRecordOutcome::Stored { id } => id,
            other => panic!("{other:?}"),
        };

        let report = store.auto_dream().unwrap();
        assert_eq!(report.scanned, 5);
        assert_eq!(report.consolidated, 3);
        assert_eq!(report.active_remaining, 2);

        let old_subj = store.get_screen_fact(id_old_subj).unwrap();
        assert!(!old_subj.active);
        assert_eq!(old_subj.supersedes_id, Some(id_new_subj));

        let dup_exact = store.get_screen_fact(id_dup_exact).unwrap();
        assert!(!dup_exact.active);
        assert_eq!(dup_exact.supersedes_id, Some(id_new_subj));

        let near_old = store.get_screen_fact(id_near_old).unwrap();
        assert!(!near_old.active);
        assert_eq!(near_old.supersedes_id, Some(id_near_new));

        // Active-only FTS5 search returns only surviving row
        let hits = store.search_facts("Target build", 5, false);
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].id, id_new_subj);
        assert!(hits[0].fact_text.contains("v1.1.0"));
    }
}
