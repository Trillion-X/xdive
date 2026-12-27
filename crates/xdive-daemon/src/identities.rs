//! Durable canonical peer identity store (`~/.xdive/identities.sqlite`, WAL-mode).
//!
//! Single source of truth for peer call-names, cross-harness alias graphs
//! (`t3:<tid>` <-> `agy:<cid>` <-> `claude:<sid>` <-> `codex:<tid>` <-> `session:<uuid>`),
//! voice-sex parity, immutable user renames (`name_locked = 1`), and persisted spawned peers.
//! Uses zero extra Cargo dependencies by linking directly against system `libsqlite3`.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::{c_char, c_int, c_void};
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::{Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

pub const DEFAULT_IDENTITIES_DB_FILENAME: &str = "identities.sqlite";
const ACTIVE_UNIQUENESS_WINDOW_MS: i64 = 14 * 86_400_000;
/// When every name was used in that time, somebody new gets one that nobody used for at least this long.
const A_NAME_RESTS_MS: i64 = 86_400_000;

// ---------------------------------------------------------------------------
// Minimal safe C-ABI bindings to system libsqlite3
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
const SQLITE_NULL: c_int = 5;
const SQLITE_OPEN_READWRITE: c_int = 0x0000_0002;
const SQLITE_OPEN_CREATE: c_int = 0x0000_0004;
const SQLITE_OPEN_FULLMUTEX: c_int = 0x0001_0000;

type SqliteDestructor = Option<unsafe extern "C" fn(*mut c_void)>;

fn sqlite_transient() -> SqliteDestructor {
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
        callback: Option<
            unsafe extern "C" fn(*mut c_void, c_int, *mut *mut c_char, *mut *mut c_char) -> c_int,
        >,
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
    fn sqlite3_column_text(stmt: *mut Sqlite3Stmt, col: c_int) -> *const u8;
    fn sqlite3_column_bytes(stmt: *mut Sqlite3Stmt, col: c_int) -> c_int;
    fn sqlite3_column_type(stmt: *mut Sqlite3Stmt, col: c_int) -> c_int;
}

unsafe fn c_errmsg(db: *mut Sqlite3) -> String {
    let p = sqlite3_errmsg(db);
    if p.is_null() {
        "unknown sqlite error".to_string()
    } else {
        CStr::from_ptr(p).to_string_lossy().into_owned()
    }
}

struct SqliteConn {
    raw: *mut Sqlite3,
}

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
    fn open(path: Option<&Path>) -> Result<Self, String> {
        let target = match path {
            Some(p) => {
                if let Some(parent) = p.parent() {
                    let _ = fs::create_dir_all(parent);
                }
                p.to_string_lossy().into_owned()
            }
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
                format!("sqlite3_open_v2 failed ({rc})")
            } else {
                let s = unsafe { c_errmsg(raw) };
                unsafe {
                    let _ = sqlite3_close(raw);
                }
                s
            };
            return Err(format!("open identities db '{target}': {msg}"));
        }
        unsafe {
            let _ = sqlite3_busy_timeout(raw, 5_000);
        }
        Ok(Self { raw })
    }

    fn exec_batch(&self, sql: &str) -> Result<(), String> {
        let c_sql = CString::new(sql.as_bytes()).map_err(|e| format!("nul in sql: {e}"))?;
        let mut err_ptr: *mut c_char = ptr::null_mut();
        let rc = unsafe {
            sqlite3_exec(
                self.raw,
                c_sql.as_ptr(),
                None,
                ptr::null_mut(),
                &mut err_ptr,
            )
        };
        if rc != SQLITE_OK {
            let msg = if !err_ptr.is_null() {
                let s = unsafe { CStr::from_ptr(err_ptr).to_string_lossy().into_owned() };
                unsafe { sqlite3_free(err_ptr as *mut c_void) };
                s
            } else {
                unsafe { c_errmsg(self.raw) }
            };
            return Err(format!("sqlite exec failed ({rc}): {msg}"));
        }
        Ok(())
    }

    fn prepare(&self, sql: &str) -> Result<SqliteStmt<'_>, String> {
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
            return Err(format!(
                "sqlite prepare failed ({rc}): {}",
                unsafe { c_errmsg(self.raw) }
            ));
        }
        Ok(SqliteStmt { raw, conn: self })
    }

    fn query_i64(&self, sql: &str) -> Result<i64, String> {
        let stmt = self.prepare(sql)?;
        match stmt.step()? {
            true => Ok(stmt.col_i64(0)),
            false => Ok(0),
        }
    }
}

struct SqliteStmt<'a> {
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
    fn bind_text(&self, idx: c_int, val: &str) -> Result<(), String> {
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
            return Err(format!(
                "bind_text({idx}) failed ({rc}): {}",
                unsafe { c_errmsg(self.conn.raw) }
            ));
        }
        Ok(())
    }

    fn bind_opt_text(&self, idx: c_int, val: Option<&str>) -> Result<(), String> {
        match val {
            Some(s) if !s.trim().is_empty() => self.bind_text(idx, s.trim()),
            _ => {
                let rc = unsafe { sqlite3_bind_null(self.raw, idx) };
                if rc != SQLITE_OK {
                    return Err(format!("bind_null({idx}) failed ({rc})"));
                }
                Ok(())
            }
        }
    }

    fn bind_i64(&self, idx: c_int, val: i64) -> Result<(), String> {
        let rc = unsafe { sqlite3_bind_int64(self.raw, idx, val) };
        if rc != SQLITE_OK {
            return Err(format!("bind_i64({idx}) failed ({rc})"));
        }
        Ok(())
    }

    fn step(&self) -> Result<bool, String> {
        let rc = unsafe { sqlite3_step(self.raw) };
        match rc {
            SQLITE_ROW => Ok(true),
            SQLITE_DONE => Ok(false),
            _ => Err(format!(
                "sqlite step failed ({rc}): {}",
                unsafe { c_errmsg(self.conn.raw) }
            )),
        }
    }

    fn col_i64(&self, col: c_int) -> i64 {
        unsafe { sqlite3_column_int64(self.raw, col) }
    }

    fn col_text(&self, col: c_int) -> String {
        let ptr = unsafe { sqlite3_column_text(self.raw, col) };
        if ptr.is_null() {
            return String::new();
        }
        let len = unsafe { sqlite3_column_bytes(self.raw, col) }.max(0) as usize;
        let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
        String::from_utf8_lossy(slice).into_owned()
    }

    fn col_opt_text(&self, col: c_int) -> Option<String> {
        if unsafe { sqlite3_column_type(self.raw, col) } == SQLITE_NULL {
            return None;
        }
        let s = self.col_text(col);
        if s.is_empty() {
            None
        } else {
            Some(s)
        }
    }
}

// ---------------------------------------------------------------------------
// Data Models & Embedded Human-Names / Voice Parity Helpers
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PeerIdentity {
    pub canonical_key: String,
    pub call_name: String,
    pub name_source: String,
    pub name_locked: bool,
    pub sex: Option<String>,
    pub voice_id: String,
    pub voice_locked: bool,
    pub avatar_seed: String,
    pub provider: Option<String>,
    pub last_session_title: Option<String>,
    pub ephemeral_role: Option<String>,
    pub room_id: String,
    pub pinned: bool,
    pub created_at_ms: i64,
    pub last_seen_at_ms: i64,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct VoiceChoice {
    pub id: String,
    #[serde(default)]
    pub sex: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct FavoriteName {
    pub name: String,
    #[serde(default)]
    pub sex: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct ResolveIdentityReq {
    pub canonical_key: String,
    pub aliases: Vec<String>,
    pub provider: Option<String>,
    pub explicit_name: Option<String>,
    pub session_title: Option<String>,
    pub favorites: Vec<FavoriteName>,
    pub voices: Vec<VoiceChoice>,
    pub live_keys: Vec<String>,
    /// What the people here are called. No AI gets the first name of one of them.
    pub people: Vec<String>,
    pub now_ms: Option<i64>,
}

fn now_epoch_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn fnv1a_64(data: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in data {
        h ^= b as u64;
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    h
}

pub fn avatar_seed_for(key: &str) -> String {
    let clean = key.trim();
    let effective = if clean.is_empty() { "xdive" } else { clean };
    let msg = format!("seat-avatar:{effective}");
    format!("{:016x}", fnv1a_64(msg.as_bytes()))
}

const NAMING_STYLES: &str = include_str!("../../../tools/give-each-ai-a-name-and-voice/read-data/naming-styles.json");

fn embedded_human_names() -> &'static Vec<FavoriteName> {
    static POOL: OnceLock<Vec<FavoriteName>> = OnceLock::new();
    POOL.get_or_init(|| {
        let parsed: Value = serde_json::from_str(NAMING_STYLES).unwrap_or(Value::Null);
        parsed
            .get("human_names")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|item| {
                        if let Some(s) = item.as_str() {
                            Some(FavoriteName {
                                name: s.to_string(),
                                sex: None,
                            })
                        } else {
                            let name = item.get("name")?.as_str()?.trim().to_string();
                            if name.is_empty() {
                                return None;
                            }
                            let sex = item
                                .get("sex")
                                .and_then(|v| v.as_str())
                                .map(|s| s.trim().to_ascii_lowercase())
                                .filter(|s| !s.is_empty());
                            Some(FavoriteName { name, sex })
                        }
                    })
                    .collect()
            })
            .unwrap_or_default()
    })
}

pub fn infer_sex_from_name(name: &str, favorites: &[FavoriteName]) -> Option<String> {
    let target = name.trim().to_ascii_lowercase();
    if target.is_empty() {
        return None;
    }
    for f in favorites {
        if f.name.trim().to_ascii_lowercase() == target {
            if let Some(ref s) = f.sex {
                return Some(s.to_ascii_lowercase());
            }
        }
    }
    for h in embedded_human_names() {
        if h.name.trim().to_ascii_lowercase() == target {
            if let Some(ref s) = h.sex {
                return Some(s.to_ascii_lowercase());
            }
        }
    }
    None
}

pub(crate) fn is_uuid_like(s: &str) -> bool {
    let b = s.as_bytes();
    if b.len() != 36 {
        return false;
    }
    for (i, &ch) in b.iter().enumerate() {
        if matches!(i, 8 | 13 | 18 | 23) {
            if ch != b'-' {
                return false;
            }
        } else if !ch.is_ascii_hexdigit() {
            return false;
        }
    }
    true
}

fn extract_uuid_suffix(key: &str) -> Option<String> {
    let base = key.trim().split('#').next().unwrap_or("");
    if is_uuid_like(base) {
        return Some(base.to_ascii_lowercase());
    }
    if let Some((_, rhs)) = base.split_once(':') {
        if is_uuid_like(rhs) {
            return Some(rhs.to_ascii_lowercase());
        }
    }
    None
}

/// Made of a beginning and an ending of ordinary names, so that it's heard right when somebody calls it. `free_since` is when a name
/// was used last, or None while somebody has it. It takes one that nobody ever had, else the one unused for the longest time, else a longer one.
fn made_up_name(key: &str, free_since: impl Fn(&str) -> Option<i64>) -> String {
    static PARTS: OnceLock<[Vec<String>; 2]> = OnceLock::new();
    let [starts, ends] = PARTS.get_or_init(|| {
        let styles: Value = serde_json::from_str(NAMING_STYLES).unwrap_or_default();
        ["starts", "ends"].map(|part| styles["name_parts"][part].as_array().into_iter().flatten().filter_map(|part| Some(part.as_str()?.to_string())).collect())
    });
    if starts.is_empty() || ends.is_empty() {
        return format!("Peer{}", fnv1a_64(key.as_bytes()) % 10_000);
    }
    let (few, mut n) = (starts.len() * ends.len(), fnv1a_64(key.as_bytes()) as usize);
    let mut middle = String::new();
    loop {
        let mut oldest = (i64::MAX, String::new());
        for _ in 0..few {
            n = n.wrapping_add(1) % few;
            let name = format!("{}{middle}{}", starts[n % starts.len()], ends[n / starts.len()]);
            match free_since(&name) {
                Some(at) if at < oldest.0 => oldest = (at, name),
                _ => continue,
            }
            if oldest.0 == i64::MIN {
                break;
            }
        }
        if oldest.0 < i64::MAX {
            return oldest.1[..1].to_uppercase() + &oldest.1[1..];
        }
        middle += &starts[n % starts.len()];
    }
}

pub fn pick_voice_sex_first(
    voices: &[VoiceChoice],
    live_counts: &HashMap<String, usize>,
    total_counts: &HashMap<String, usize>,
    preferred_sex: Option<&str>,
    key: &str,
) -> String {
    if voices.is_empty() {
        return String::new();
    }
    let n = voices.len();
    let start_offset = (fnv1a_64(key.as_bytes()) as usize) % n;
    let pref = preferred_sex.map(|s| s.trim().to_ascii_lowercase());

    let mut best_idx = 0usize;
    let mut best_rank: Option<(usize, usize, usize, usize)> = None;
    for (idx, voice) in voices.iter().enumerate() {
        let sex_mismatch = match (pref.as_deref(), voice.sex.as_deref()) {
            (Some(ps), Some(vs)) if !ps.is_empty() && ps.eq_ignore_ascii_case(vs) => 0usize,
            (Some(ps), _) if !ps.is_empty() => 1usize,
            _ => 0usize,
        };
        let lc = *live_counts.get(&voice.id).unwrap_or(&0);
        let tc = *total_counts.get(&voice.id).unwrap_or(&0);
        let tie = (idx + n - start_offset) % n;
        let rank = (sex_mismatch, lc, tc, tie);
        if best_rank.map(|br| rank < br).unwrap_or(true) {
            best_rank = Some(rank);
            best_idx = idx;
        }
    }
    voices[best_idx].id.clone()
}

// ---------------------------------------------------------------------------
// IdentityStore (Single Canonical WAL-mode SQLite Store)
// ---------------------------------------------------------------------------

pub struct IdentityStore {
    conn: Mutex<SqliteConn>,
    db_path: Option<PathBuf>,
}

const SCHEMA_SQL: &str = r#"
PRAGMA journal_mode=WAL;
PRAGMA synchronous=NORMAL;
PRAGMA foreign_keys=ON;

CREATE TABLE IF NOT EXISTS peer_identities (
    canonical_key      TEXT PRIMARY KEY,
    call_name          TEXT NOT NULL,
    name_source        TEXT NOT NULL,
    name_locked        INTEGER NOT NULL DEFAULT 0,
    sex                TEXT,
    voice_id           TEXT NOT NULL,
    voice_locked       INTEGER NOT NULL DEFAULT 0,
    avatar_seed        TEXT NOT NULL,
    provider           TEXT,
    last_session_title TEXT,
    ephemeral_role     TEXT,
    room_id            TEXT NOT NULL DEFAULT 'main',
    pinned             INTEGER NOT NULL DEFAULT 0,
    created_at_ms      INTEGER NOT NULL,
    last_seen_at_ms    INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS peer_identity_aliases (
    alias_key          TEXT PRIMARY KEY,
    canonical_key      TEXT NOT NULL REFERENCES peer_identities(canonical_key) ON DELETE CASCADE,
    alias_kind         TEXT NOT NULL,
    created_at_ms      INTEGER NOT NULL
);

-- The picture each AI was given. A table of its own, so an older xdive opens the same file as before.
CREATE TABLE IF NOT EXISTS peer_identity_characters (
    canonical_key      TEXT PRIMARY KEY,
    character          TEXT NOT NULL,
    by_person          INTEGER NOT NULL,
    chosen_at_ms       INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS spawned_peers_store (
    peer_id            TEXT PRIMARY KEY,
    payload_json       TEXT NOT NULL,
    updated_at_ms      INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS counted_on (
    how                TEXT NOT NULL,
    place              INTEGER NOT NULL,
    payload_json       TEXT NOT NULL,
    PRIMARY KEY (how, place)
);

CREATE INDEX IF NOT EXISTS idx_peer_identities_active_name
    ON peer_identities(LOWER(call_name), last_seen_at_ms);
CREATE INDEX IF NOT EXISTS idx_peer_aliases_canonical
    ON peer_identity_aliases(canonical_key);
"#;

/// An AI's pictures: under its own key, and under every key that was merged into it.
const ITS_CHARACTERS: &str = "FROM peer_identity_characters WHERE (canonical_key = ?1 OR canonical_key IN \
    (SELECT alias_key FROM peer_identity_aliases WHERE canonical_key = ?1))";

impl IdentityStore {
    pub fn open(data_dir: &Path) -> Result<Self, String> {
        let _ = fs::create_dir_all(data_dir);
        let db_path = data_dir.join(DEFAULT_IDENTITIES_DB_FILENAME);
        let conn = SqliteConn::open(Some(&db_path))?;
        conn.exec_batch(SCHEMA_SQL)?;
        // A connection never comes back after its program ended. A month is far longer than any of them runs.
        conn.exec_batch(&format!("DELETE FROM peer_identity_aliases WHERE alias_key LIKE 'client:mcp%' AND created_at_ms < {}", now_epoch_ms() - 30 * 86_400_000))?;
        let store = Self {
            conn: Mutex::new(conn),
            db_path: Some(db_path),
        };
        let legacy_seats = data_dir.join("seats.json");
        if legacy_seats.is_file() {
            let _ = store.migrate_legacy_seats_if_empty(&legacy_seats);
        }
        Ok(store)
    }

    pub fn open_in_memory() -> Result<Self, String> {
        let conn = SqliteConn::open(None)?;
        conn.exec_batch(SCHEMA_SQL)?;
        Ok(Self {
            conn: Mutex::new(conn),
            db_path: None,
        })
    }

    pub fn db_path(&self) -> Option<&Path> {
        self.db_path.as_deref()
    }

    fn migrate_legacy_seats_if_empty(&self, legacy_path: &Path) -> Result<usize, String> {
        let conn = self.conn.lock().map_err(|_| "identity db mutex poisoned")?;
        let existing = conn.query_i64("SELECT COUNT(*) FROM peer_identities")?;
        if existing > 0 {
            return Ok(0);
        }
        let raw = fs::read_to_string(legacy_path)
            .map_err(|e| format!("read legacy seats.json: {e}"))?;
        let parsed: Value = serde_json::from_str(&raw)
            .map_err(|e| format!("parse legacy seats.json: {e}"))?;
        let Some(obj) = parsed.as_object() else {
            return Ok(0);
        };
        let now = now_epoch_ms();
        // Stamp migrated historical seats slightly older than the 14d window unless locked,
        // so 500+ dead legacy seats do not block user favorites while still preserving their
        // exact mapping if any old session is resumed!
        let legacy_seen_ms = now - ACTIVE_UNIQUENESS_WINDOW_MS - 86_400_000;
        let mut count = 0usize;
        let _ = conn.exec_batch("BEGIN IMMEDIATE;");
        for (k, v) in obj {
            let Some(m) = v.as_object() else {
                continue;
            };
            let canonical_key = k.trim();
            if canonical_key.is_empty() {
                continue;
            }
            let call_name = m
                .get("name")
                .and_then(|x| x.as_str())
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .unwrap_or("Peer");
            let voice_id = m
                .get("voice")
                .and_then(|x| x.as_str())
                .map(|s| s.trim())
                .unwrap_or("");
            let provider = m
                .get("provider")
                .and_then(|x| x.as_str())
                .map(|s| s.trim())
                .filter(|s| !s.is_empty());
            let avatar_seed = m
                .get("avatar_seed")
                .and_then(|x| x.as_str())
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| avatar_seed_for(canonical_key));
            let name_source = m
                .get("name_source")
                .and_then(|x| x.as_str())
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .unwrap_or("legacy_migrated");
            let name_locked = matches!(
                name_source,
                "user_renamed" | "renamed" | "explicit" | "agent_claimed"
            ) || m.get("name_locked").and_then(|x| x.as_bool()).unwrap_or(false);
            let pinned = m.get("pinned").and_then(|x| x.as_bool()).unwrap_or(false);
            let sex = infer_sex_from_name(call_name, &[]);

            let stmt = conn.prepare(
                "INSERT OR IGNORE INTO peer_identities \
                 (canonical_key, call_name, name_source, name_locked, sex, voice_id, voice_locked, \
                  avatar_seed, provider, last_session_title, ephemeral_role, room_id, pinned, \
                  created_at_ms, last_seen_at_ms) \
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, 0, ?7, ?8, NULL, NULL, 'main', ?9, ?10, ?11)",
            )?;
            stmt.bind_text(1, canonical_key)?;
            stmt.bind_text(2, call_name)?;
            stmt.bind_text(3, name_source)?;
            stmt.bind_i64(4, if name_locked { 1 } else { 0 })?;
            stmt.bind_opt_text(5, sex.as_deref())?;
            stmt.bind_text(6, voice_id)?;
            stmt.bind_text(7, &avatar_seed)?;
            stmt.bind_opt_text(8, provider)?;
            stmt.bind_i64(9, if pinned { 1 } else { 0 })?;
            stmt.bind_i64(10, legacy_seen_ms)?;
            stmt.bind_i64(11, if name_locked || pinned { now } else { legacy_seen_ms })?;
            let _ = stmt.step()?;

            if let Some(uuid) = extract_uuid_suffix(canonical_key) {
                for pfx in ["session", "agy", "t3", "claude", "codex"] {
                    let alias = format!("{pfx}:{uuid}");
                    if alias != canonical_key {
                        let astmt = conn.prepare(
                            "INSERT OR IGNORE INTO peer_identity_aliases \
                             (alias_key, canonical_key, alias_kind, created_at_ms) \
                             VALUES (?1, ?2, 'legacy_seat', ?3)",
                        )?;
                        astmt.bind_text(1, &alias)?;
                        astmt.bind_text(2, canonical_key)?;
                        astmt.bind_i64(3, now)?;
                        let _ = astmt.step();
                    }
                }
            }
            count += 1;
        }
        let _ = conn.exec_batch("COMMIT;");
        Ok(count)
    }

    fn read_identity_locked(conn: &SqliteConn, canonical_key: &str) -> Result<Option<PeerIdentity>, String> {
        let stmt = conn.prepare(
            "SELECT canonical_key, call_name, name_source, name_locked, sex, voice_id, \
                    voice_locked, avatar_seed, provider, last_session_title, ephemeral_role, \
                    room_id, pinned, created_at_ms, last_seen_at_ms \
             FROM peer_identities WHERE canonical_key = ?1",
        )?;
        stmt.bind_text(1, canonical_key)?;
        if !stmt.step()? {
            return Ok(None);
        }
        Ok(Some(PeerIdentity {
            canonical_key: stmt.col_text(0),
            call_name: stmt.col_text(1),
            name_source: stmt.col_text(2),
            name_locked: stmt.col_i64(3) != 0,
            sex: stmt.col_opt_text(4),
            voice_id: stmt.col_text(5),
            voice_locked: stmt.col_i64(6) != 0,
            avatar_seed: stmt.col_text(7),
            provider: stmt.col_opt_text(8),
            last_session_title: stmt.col_opt_text(9),
            ephemeral_role: stmt.col_opt_text(10),
            room_id: stmt.col_text(11),
            pinned: stmt.col_i64(12) != 0,
            created_at_ms: stmt.col_i64(13),
            last_seen_at_ms: stmt.col_i64(14),
        }))
    }

    fn resolve_key_locked(conn: &SqliteConn, raw_key: &str) -> Result<Option<String>, String> {
        let base = raw_key.trim().split('#').next().unwrap_or("").trim();
        if base.is_empty() {
            return Ok(None);
        }
        // 1. Direct primary key
        {
            let stmt = conn.prepare("SELECT canonical_key FROM peer_identities WHERE canonical_key = ?1")?;
            stmt.bind_text(1, base)?;
            if stmt.step()? {
                return Ok(Some(stmt.col_text(0)));
            }
        }
        // 2. Direct alias lookup
        {
            let stmt = conn.prepare("SELECT canonical_key FROM peer_identity_aliases WHERE alias_key = ?1")?;
            stmt.bind_text(1, base)?;
            if stmt.step()? {
                return Ok(Some(stmt.col_text(0)));
            }
        }
        // 3. Cross-prefix UUID lookup
        if let Some(uuid) = extract_uuid_suffix(base) {
            for pfx in ["t3", "agy", "session", "claude", "codex"] {
                let candidate = format!("{pfx}:{uuid}");
                let stmt = conn.prepare("SELECT canonical_key FROM peer_identities WHERE canonical_key = ?1")?;
                stmt.bind_text(1, &candidate)?;
                if stmt.step()? {
                    return Ok(Some(stmt.col_text(0)));
                }
                let astmt = conn.prepare("SELECT canonical_key FROM peer_identity_aliases WHERE alias_key = ?1")?;
                astmt.bind_text(1, &candidate)?;
                if astmt.step()? {
                    return Ok(Some(astmt.col_text(0)));
                }
            }
        }
        // 4. Bare / client: normalization
        if let Some(bare) = base.strip_prefix("client:") {
            let stmt = conn.prepare("SELECT canonical_key FROM peer_identities WHERE canonical_key = ?1")?;
            stmt.bind_text(1, bare)?;
            if stmt.step()? {
                return Ok(Some(stmt.col_text(0)));
            }
        } else {
            let prefixed = format!("client:{base}");
            let stmt = conn.prepare("SELECT canonical_key FROM peer_identities WHERE canonical_key = ?1")?;
            stmt.bind_text(1, &prefixed)?;
            if stmt.step()? {
                return Ok(Some(stmt.col_text(0)));
            }
        }
        Ok(None)
    }

    pub fn resolve_alias(&self, key: &str) -> Option<String> {
        let conn = self.conn.lock().ok()?;
        Self::resolve_key_locked(&conn, key).ok().flatten()
    }

    /// Differs after two names became one, so that what holds keys knows when to ask `resolve_alias` again.
    pub fn alias_stamp(&self) -> Option<(i64, i64)> {
        let conn = self.conn.lock().ok()?;
        let stmt = conn.prepare("SELECT COUNT(*), COALESCE(MAX(rowid), 0) FROM peer_identity_aliases").ok()?;
        stmt.step().ok()?.then(|| (stmt.col_i64(0), stmt.col_i64(1)))
    }

    pub fn get_identity(&self, id_or_alias: &str) -> Option<PeerIdentity> {
        let conn = self.conn.lock().ok()?;
        let ck = Self::resolve_key_locked(&conn, id_or_alias).ok()??;
        Self::read_identity_locked(&conn, &ck).ok().flatten()
    }

    /// Every name a chat goes by, its lasting key first.
    pub fn names_of(&self, key: &str) -> Vec<String> {
        let mut names = vec![key.to_string()];
        let Ok(conn) = self.conn.lock() else { return names };
        let _ = conn.prepare("SELECT alias_key FROM peer_identity_aliases WHERE canonical_key = ?1 ORDER BY alias_key").and_then(|stmt| {
            stmt.bind_text(1, key)?;
            while stmt.step()? {
                names.push(stmt.col_text(0));
            }
            Ok(())
        });
        names
    }

    /// All of it or nothing.
    fn together<T>(conn: &SqliteConn, work: impl FnOnce() -> Result<T, String>) -> Result<T, String> {
        conn.exec_batch("BEGIN IMMEDIATE; PRAGMA defer_foreign_keys = ON;")?;
        let done = work().and_then(|done| conn.exec_batch("COMMIT;").map(|()| done));
        if done.is_err() {
            let _ = conn.exec_batch("ROLLBACK;");
        }
        done
    }

    /// A name the person gave beats one an AI asked for, and that beats one it was given.
    fn weight_of_name(who: &PeerIdentity) -> i32 {
        if who.name_source == "user_renamed" { 2 } else { i32::from(who.name_locked) }
    }

    /// When two turn out to be one, what the person chose for `from` goes along to `to`: the name, the voice and the pin.
    /// `newer` says that it was chosen later.
    fn carry_over(conn: &SqliteConn, from: &PeerIdentity, to: &PeerIdentity, newer: bool) -> Result<(), String> {
        let (theirs, own) = (Self::weight_of_name(from), Self::weight_of_name(to));
        let name = if theirs > own || (newer && theirs == own && theirs > 0) { from } else { to };
        let voice = if from.voice_locked && (newer || !to.voice_locked) { from } else { to };
        let stmt = conn.prepare(
            "UPDATE peer_identities SET call_name = ?1, name_source = ?2, name_locked = ?3, sex = ?4, voice_id = ?5, voice_locked = ?6, \
             pinned = ?7, last_session_title = ?8, last_seen_at_ms = ?9 WHERE canonical_key = ?10",
        )?;
        stmt.bind_text(1, &name.call_name)?;
        stmt.bind_text(2, &name.name_source)?;
        stmt.bind_i64(3, i64::from(name.name_locked))?;
        stmt.bind_opt_text(4, name.sex.as_deref())?;
        stmt.bind_text(5, &voice.voice_id)?;
        stmt.bind_i64(6, i64::from(voice.voice_locked))?;
        stmt.bind_i64(7, i64::from(from.pinned || to.pinned))?;
        stmt.bind_opt_text(8, to.last_session_title.as_deref().or(from.last_session_title.as_deref()))?;
        stmt.bind_i64(9, from.last_seen_at_ms.max(to.last_seen_at_ms))?;
        stmt.bind_text(10, &to.canonical_key)?;
        stmt.step().map(drop)
    }

    /// The connections that have, or had, a seat of this kind: `client:<id>` and the seat.
    pub fn connections_at(&self, kind: &str) -> Vec<(String, String)> {
        let Ok(conn) = self.conn.lock() else { return Vec::new() };
        let look = || {
            let stmt = conn.prepare("SELECT alias_key, canonical_key FROM peer_identity_aliases WHERE alias_key LIKE 'client:%' AND substr(canonical_key, 1, length(?1)) = ?1")?;
            stmt.bind_text(1, kind)?;
            let mut found = Vec::new();
            while stmt.step()? {
                found.push((stmt.col_text(0), stmt.col_text(1)));
            }
            Ok::<_, String>(found)
        };
        look().unwrap_or_default()
    }

    pub fn forget_alias(&self, alias_key: &str) {
        let Ok(conn) = self.conn.lock() else { return };
        let _ = conn.prepare("DELETE FROM peer_identity_aliases WHERE alias_key = ?1").and_then(|stmt| {
            stmt.bind_text(1, alias_key)?;
            stmt.step().map(drop)
        });
    }

    /// Link `alias_key` to `canonical_key`. If BOTH already exist as separate identity rows,
    /// deterministically merges them into ONE identity (keeping any `name_locked=1` row).
    pub fn register_alias(
        &self,
        canonical_key: &str,
        alias_key: &str,
        alias_kind: &str,
    ) -> Result<String, String> {
        let ck_raw = canonical_key.trim();
        let ak_raw = alias_key.trim();
        if ck_raw.is_empty() || ak_raw.is_empty() || ck_raw == ak_raw {
            return Ok(ck_raw.to_string());
        }
        let conn = self.conn.lock().map_err(|_| "identity db mutex poisoned")?;
        let now = now_epoch_ms();
        let resolved_a = Self::resolve_key_locked(&conn, ck_raw)?;
        let resolved_b = Self::resolve_key_locked(&conn, ak_raw)?;

        match (resolved_a, resolved_b) {
            (Some(ka), Some(kb)) if ka == kb => Ok(ka),
            (Some(ka), Some(kb)) => {
                // Both exist as separate rows -> merge loser into winner!
                let id_a = Self::read_identity_locked(&conn, &ka)?;
                let id_b = Self::read_identity_locked(&conn, &kb)?;
                let (winner, loser) = match (id_a, id_b) {
                    (Some(a), Some(b)) => {
                        let age = |who: &PeerIdentity| (std::cmp::Reverse(Self::weight_of_name(who)), who.created_at_ms);
                        if age(&a) <= age(&b) { (a, b) } else { (b, a) }
                    }
                    _ => return Ok(ka),
                };
                Self::together(&conn, || {
                // Re-point all aliases of loser to winner
                {
                    let stmt = conn.prepare(
                        "UPDATE peer_identity_aliases SET canonical_key = ?1 WHERE canonical_key = ?2",
                    )?;
                    stmt.bind_text(1, &winner.canonical_key)?;
                    stmt.bind_text(2, &loser.canonical_key)?;
                    let _ = stmt.step()?;
                }
                Self::carry_over(&conn, &loser, &winner, false)?;
                // Delete loser row and register loser's key as alias of winner
                {
                    let stmt = conn.prepare("DELETE FROM peer_identities WHERE canonical_key = ?1")?;
                    stmt.bind_text(1, &loser.canonical_key)?;
                    let _ = stmt.step()?;
                }
                for key_to_alias in [loser.canonical_key.as_str(), ck_raw, ak_raw] {
                    if key_to_alias != winner.canonical_key {
                        let stmt = conn.prepare(
                            "INSERT OR REPLACE INTO peer_identity_aliases \
                             (alias_key, canonical_key, alias_kind, created_at_ms) \
                             VALUES (?1, ?2, ?3, ?4)",
                        )?;
                        stmt.bind_text(1, key_to_alias)?;
                        stmt.bind_text(2, &winner.canonical_key)?;
                        stmt.bind_text(3, alias_kind)?;
                        stmt.bind_i64(4, now)?;
                        let _ = stmt.step()?;
                    }
                }
                Ok(())
                })?;
                Ok(winner.canonical_key)
            }
            (Some(ka), None) => {
                let stmt = conn.prepare(
                    "INSERT OR REPLACE INTO peer_identity_aliases \
                     (alias_key, canonical_key, alias_kind, created_at_ms) \
                     VALUES (?1, ?2, ?3, ?4)",
                )?;
                stmt.bind_text(1, ak_raw)?;
                stmt.bind_text(2, &ka)?;
                stmt.bind_text(3, alias_kind)?;
                stmt.bind_i64(4, now)?;
                let _ = stmt.step()?;
                Ok(ka)
            }
            (None, Some(kb)) => {
                let stmt = conn.prepare(
                    "INSERT OR REPLACE INTO peer_identity_aliases \
                     (alias_key, canonical_key, alias_kind, created_at_ms) \
                     VALUES (?1, ?2, ?3, ?4)",
                )?;
                stmt.bind_text(1, ck_raw)?;
                stmt.bind_text(2, &kb)?;
                stmt.bind_text(3, alias_kind)?;
                stmt.bind_i64(4, now)?;
                let _ = stmt.step()?;
                Ok(kb)
            }
            (None, None) => Ok(ck_raw.to_string()),
        }
    }

    /// Who a chat is. All its names become one identity. `before` is the key it had so far: a chat that had only a seat takes
    /// who it was there along, and the seat is free again.
    pub fn identity_of_chat(&self, names: &[String], before: Option<&str>, req: ResolveIdentityReq) -> Result<PeerIdentity, String> {
        let (first, others) = names.split_first().ok_or("a chat needs a name of its own")?;
        if let Some(seat) = before.filter(|key| key.starts_with("seat:") && !names.iter().any(|name| name == key)) {
            self.leave_seat(seat, names)?;
        }
        for other in others {
            self.register_alias(first, other, "same_chat")?;
        }
        self.resolve_or_assign(ResolveIdentityReq { canonical_key: first.clone(), aliases: others.to_vec(), ..req })
    }

    fn leave_seat(&self, seat: &str, names: &[String]) -> Result<(), String> {
        let conn = self.conn.lock().map_err(|_| "identity db mutex poisoned")?;
        let Some(was) = Self::read_identity_locked(&conn, seat)? else { return Ok(()) };
        let mut known = None;
        for name in names {
            known = known.or(Self::resolve_key_locked(&conn, name)?);
        }
        let set = |sql: &str, key: &str| -> Result<(), String> {
            let stmt = conn.prepare(sql)?;
            stmt.bind_text(1, key)?;
            stmt.bind_text(2, seat)?;
            stmt.step().map(drop)
        };
        Self::together(&conn, || {
            let key = known.as_deref().unwrap_or(&names[0]);
            // Its connection goes along, so it is found again when xdive starts again.
            set("UPDATE peer_identity_aliases SET canonical_key = ?1 WHERE canonical_key = ?2", key)?;
            // Its face goes along too, but never one it gave itself over one the person chose.
            set("UPDATE OR REPLACE peer_identity_characters SET canonical_key = ?1 WHERE canonical_key = ?2 AND (by_person = 1 OR NOT EXISTS \
                (SELECT 1 FROM peer_identity_characters WHERE canonical_key = ?1 AND by_person = 1))", key)?;
            set("DELETE FROM peer_identity_characters WHERE canonical_key = ?2 AND canonical_key <> ?1", key)?;
            let Some(is) = known.as_deref().map(|key| Self::read_identity_locked(&conn, key)).transpose()?.flatten() else {
                return set("UPDATE peer_identities SET canonical_key = ?1 WHERE canonical_key = ?2", key);
            };
            // It was here before, so it is who it was then. What was chosen for it in its seat was meant for it. A seat that
            // nobody touched keeps its name for the next one.
            if !(was.name_locked || was.voice_locked || was.pinned) {
                return Ok(());
            }
            Self::carry_over(&conn, &was, &is, true)?;
            set("DELETE FROM peer_identities WHERE canonical_key = ?2 AND canonical_key <> ?1", key)
        })
    }

    /// Picks a name: the one it asked for, else one the person likes, else a person's name that nobody has. When all are taken
    /// it is the one nobody used for the longest time, and only then a made-up one.
    fn pick_name(conn: &SqliteConn, req: &ResolveIdentityReq, key: &str, now: i64) -> Result<(String, Option<String>, &'static str), String> {
        if let Some(asked) = req.explicit_name.as_deref().map(str::trim).filter(|name| !name.is_empty()) {
            return Ok((asked.to_string(), infer_sex_from_name(asked, &req.favorites), "agent_claimed"));
        }
        let mut last_used: HashMap<String, i64> = HashMap::new();
        let stmt = conn.prepare("SELECT LOWER(call_name), MAX(CASE WHEN name_locked = 1 OR pinned = 1 THEN ?1 ELSE last_seen_at_ms END) FROM peer_identities GROUP BY 1")?;
        stmt.bind_i64(1, i64::MAX)?;
        while stmt.step()? {
            last_used.insert(stmt.col_text(0), stmt.col_i64(1));
        }
        // One that has been here for days is still here.
        for key in &req.live_keys {
            if let Some(who) = Self::resolve_key_locked(conn, key)?.map(|key| Self::read_identity_locked(conn, &key)).transpose()?.flatten() {
                last_used.insert(who.call_name.to_lowercase(), i64::MAX);
            }
        }
        // "That's Sam" is about one of them, and the person may well be the other.
        for name in req.people.iter().filter_map(|name| name.split_whitespace().next()) {
            last_used.insert(name.to_ascii_lowercase(), i64::MAX);
        }
        let used = |name: &FavoriteName| last_used.get(&name.name.trim().to_ascii_lowercase()).copied();
        let rested = |name: &FavoriteName, ms: i64| !name.name.trim().is_empty() && used(name).is_none_or(|at| at < now - ms);
        let is_free = |name: &&FavoriteName| rested(name, ACTIVE_UNIQUENESS_WINDOW_MS);
        if let Some(liked) = req.favorites.iter().find(is_free) {
            let sex = liked.sex.clone().or_else(|| infer_sex_from_name(&liked.name, &req.favorites));
            return Ok((liked.name.trim().to_string(), sex, "favorite"));
        }
        let pool = embedded_human_names();
        let start = fnv1a_64(format!("human-name:{key}").as_bytes()) as usize % pool.len().max(1);
        let mut names = pool.iter().cycle().skip(start).take(pool.len());
        let long_unused = || pool.iter().filter(|name| rested(name, A_NAME_RESTS_MS)).min_by_key(|name| used(name));
        if let Some(name) = names.find(is_free).or_else(long_unused) {
            return Ok((name.name.clone(), name.sex.clone(), "human_pool"));
        }
        let free_since = |name: &str| Some(last_used.get(name).copied().unwrap_or(i64::MIN)).filter(|at| *at < now - A_NAME_RESTS_MS);
        Ok((made_up_name(key, free_since), None, "phonetic"))
    }

    fn voice_usage_counts_locked(
        conn: &SqliteConn,
        live_keys: &[String],
    ) -> Result<(HashMap<String, usize>, HashMap<String, usize>), String> {
        let mut live_canonical: HashSet<String> = HashSet::new();
        for lk in live_keys {
            if let Some(ck) = Self::resolve_key_locked(conn, lk)? {
                live_canonical.insert(ck);
            }
        }
        let mut live_counts: HashMap<String, usize> = HashMap::new();
        let mut total_counts: HashMap<String, usize> = HashMap::new();
        let stmt = conn.prepare("SELECT canonical_key, voice_id FROM peer_identities")?;
        while stmt.step()? {
            let ck = stmt.col_text(0);
            let vid = stmt.col_text(1);
            if vid.is_empty() {
                continue;
            }
            *total_counts.entry(vid.clone()).or_insert(0) += 1;
            if live_canonical.contains(&ck) {
                *live_counts.entry(vid).or_insert(0) += 1;
            }
        }
        Ok((live_counts, total_counts))
    }

    pub fn resolve_or_assign(&self, req: ResolveIdentityReq) -> Result<PeerIdentity, String> {
        let conn = self.conn.lock().map_err(|_| "identity db mutex poisoned")?;
        let now = req.now_ms.unwrap_or_else(now_epoch_ms);
        let primary_raw = req.canonical_key.trim().split('#').next().unwrap_or("").trim();
        let mut search_keys: Vec<String> = Vec::new();
        if !primary_raw.is_empty() {
            search_keys.push(primary_raw.to_string());
        }
        for a in &req.aliases {
            let clean = a.trim().split('#').next().unwrap_or("").trim();
            if !clean.is_empty() && !search_keys.iter().any(|x| x == clean) {
                search_keys.push(clean.to_string());
            }
        }
        let canonical_target = search_keys
            .first()
            .cloned()
            .unwrap_or_else(|| format!("peer:{}", now));

        let mut existing_key: Option<String> = None;
        for k in &search_keys {
            if let Some(found) = Self::resolve_key_locked(&conn, k)? {
                existing_key = Some(found);
                break;
            }
        }

        if let Some(ck) = existing_key {
            let mut ident = Self::read_identity_locked(&conn, &ck)?
                .ok_or_else(|| format!("resolved identity missing for {ck}"))?;
            // Register any newly discovered aliases pointing to `ck`
            for alias in &search_keys {
                if alias != &ck {
                    let astmt = conn.prepare(
                        "INSERT OR IGNORE INTO peer_identity_aliases \
                         (alias_key, canonical_key, alias_kind, created_at_ms) \
                         VALUES (?1, ?2, 'discovered', ?3)",
                    )?;
                    astmt.bind_text(1, alias)?;
                    astmt.bind_text(2, &ck)?;
                    astmt.bind_i64(3, now)?;
                    let _ = astmt.step();
                }
            }
            let mut changed = false;
            // Those at work are looked at every two seconds. Written down once a minute is enough.
            if ident.last_seen_at_ms < now - 60_000 {
                ident.last_seen_at_ms = now;
                changed = true;
            }
            if ident.provider.is_none() {
                if let Some(ref p) = req.provider {
                    if !p.trim().is_empty() {
                        ident.provider = Some(p.trim().to_string());
                        changed = true;
                    }
                }
            }
            if let Some(ref title) = req.session_title {
                let t = title.trim();
                if !t.is_empty() && ident.last_session_title.as_deref() != Some(t) {
                    ident.last_session_title = Some(t.to_string());
                    changed = true;
                }
            }
            // Before xdive kept names here, it made some out of the words of a chat ("Wave Web", "What").
            let is_a_name = |name: &str| req.favorites.iter().chain(embedded_human_names()).any(|n| n.name.trim().eq_ignore_ascii_case(name));
            if !ident.name_locked && ident.name_source == "legacy_migrated" && !is_a_name(&ident.call_name) {
                let (name, sex, source) = Self::pick_name(&conn, &req, &ck, now)?;
                (ident.call_name, ident.sex, ident.name_source) = (name, sex, source.to_string());
                changed = true;
            }
            if !ident.name_locked {
                if let Some(ref exp) = req.explicit_name {
                    let e = exp.trim();
                    if !e.is_empty() && ident.call_name != e {
                        ident.call_name = e.to_string();
                        ident.name_source = "agent_claimed".to_string();
                        ident.name_locked = true;
                        ident.sex = infer_sex_from_name(e, &req.favorites);
                        changed = true;
                    }
                }
            }
            // Repair voice if missing, no longer offered or mismatched with locked sex while voice isn't user-locked
            if !ident.voice_locked && !req.voices.is_empty() {
                let needs_voice = ident.voice_id.trim().is_empty()
                    || !req.voices.iter().any(|v| crate::voice::speaks_with::is_voice(&v.id, &ident.voice_id))
                    || ident.sex.as_deref().map(|sex| {
                        req.voices
                            .iter()
                            .find(|v| v.id == ident.voice_id)
                            .and_then(|v| v.sex.as_deref())
                            .map(|vs| !vs.eq_ignore_ascii_case(sex))
                            .unwrap_or(false)
                    }).unwrap_or(false);
                if needs_voice {
                    let (lc, tc) = Self::voice_usage_counts_locked(&conn, &req.live_keys)?;
                    let picked = pick_voice_sex_first(
                        &req.voices,
                        &lc,
                        &tc,
                        ident.sex.as_deref(),
                        &ident.canonical_key,
                    );
                    if !picked.is_empty() && picked != ident.voice_id {
                        ident.voice_id = picked;
                        changed = true;
                    }
                }
            }
            if changed {
                let stmt = conn.prepare(
                    "UPDATE peer_identities \
                     SET call_name = ?1, name_source = ?2, name_locked = ?3, sex = ?4, \
                         voice_id = ?5, provider = ?6, last_session_title = ?7, last_seen_at_ms = ?8 \
                     WHERE canonical_key = ?9",
                )?;
                stmt.bind_text(1, &ident.call_name)?;
                stmt.bind_text(2, &ident.name_source)?;
                stmt.bind_i64(3, if ident.name_locked { 1 } else { 0 })?;
                stmt.bind_opt_text(4, ident.sex.as_deref())?;
                stmt.bind_text(5, &ident.voice_id)?;
                stmt.bind_opt_text(6, ident.provider.as_deref())?;
                stmt.bind_opt_text(7, ident.last_session_title.as_deref())?;
                stmt.bind_i64(8, ident.last_seen_at_ms)?;
                stmt.bind_text(9, &ident.canonical_key)?;
                let _ = stmt.step()?;
            }
            return Ok(ident);
        }

        let (call_name, sex, name_source) = Self::pick_name(&conn, &req, &canonical_target, now)?;
        // A name it asked for is its own.
        let name_locked = name_source == "agent_claimed";
        let name_source = name_source.to_string();

        let (lc, tc) = Self::voice_usage_counts_locked(&conn, &req.live_keys)?;
        let voice_id = pick_voice_sex_first(
            &req.voices,
            &lc,
            &tc,
            sex.as_deref(),
            &canonical_target,
        );
        let avatar_seed = avatar_seed_for(&canonical_target);

        let stmt = conn.prepare(
            "INSERT INTO peer_identities \
             (canonical_key, call_name, name_source, name_locked, sex, voice_id, voice_locked, \
              avatar_seed, provider, last_session_title, ephemeral_role, room_id, pinned, \
              created_at_ms, last_seen_at_ms) \
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, 0, ?7, ?8, ?9, NULL, 'main', 0, ?10, ?11)",
        )?;
        stmt.bind_text(1, &canonical_target)?;
        stmt.bind_text(2, &call_name)?;
        stmt.bind_text(3, &name_source)?;
        stmt.bind_i64(4, if name_locked { 1 } else { 0 })?;
        stmt.bind_opt_text(5, sex.as_deref())?;
        stmt.bind_text(6, &voice_id)?;
        stmt.bind_text(7, &avatar_seed)?;
        stmt.bind_opt_text(8, req.provider.as_deref())?;
        stmt.bind_opt_text(9, req.session_title.as_deref())?;
        stmt.bind_i64(10, now)?;
        stmt.bind_i64(11, now)?;
        let _ = stmt.step()?;

        for alias in search_keys.iter().skip(1) {
            if alias != &canonical_target {
                let astmt = conn.prepare(
                    "INSERT OR IGNORE INTO peer_identity_aliases \
                     (alias_key, canonical_key, alias_kind, created_at_ms) \
                     VALUES (?1, ?2, 'initial', ?3)",
                )?;
                astmt.bind_text(1, alias)?;
                astmt.bind_text(2, &canonical_target)?;
                astmt.bind_i64(3, now)?;
                let _ = astmt.step();
            }
        }

        Ok(PeerIdentity {
            canonical_key: canonical_target,
            call_name,
            name_source,
            name_locked,
            sex,
            voice_id,
            voice_locked: false,
            avatar_seed,
            provider: req.provider.filter(|s| !s.trim().is_empty()),
            last_session_title: req.session_title.filter(|s| !s.trim().is_empty()),
            ephemeral_role: None,
            room_id: "main".to_string(),
            pinned: false,
            created_at_ms: now,
            last_seen_at_ms: now,
        })
    }

    pub fn rename_identity(
        &self,
        id_or_alias: &str,
        new_name: Option<&str>,
        new_voice: Option<&str>,
        pinned: Option<bool>,
        provider: Option<&str>,
        lock_as_user: bool,
    ) -> Result<PeerIdentity, String> {
        let conn = self.conn.lock().map_err(|_| "identity db mutex poisoned")?;
        let now = now_epoch_ms();
        let clean_key = id_or_alias.trim().split('#').next().unwrap_or("").trim();
        if clean_key.is_empty() {
            return Err("rename_identity requires non-empty id".to_string());
        }
        let resolved = Self::resolve_key_locked(&conn, clean_key)?;
        if let Some(ck) = resolved {
            let mut ident = Self::read_identity_locked(&conn, &ck)?
                .ok_or_else(|| format!("identity not found: {ck}"))?;
            if let Some(nm) = new_name.map(|s| s.trim()).filter(|s| !s.is_empty()) {
                if lock_as_user || !ident.name_locked || ident.name_source == "agent_claimed" {
                    ident.call_name = nm.to_string();
                    ident.name_source = if lock_as_user {
                        "user_renamed".to_string()
                    } else {
                        "agent_claimed".to_string()
                    };
                    ident.name_locked = true;
                    ident.sex = infer_sex_from_name(nm, &[]);
                }
            }
            if let Some(v) = new_voice.map(|s| s.trim()).filter(|s| !s.is_empty()) {
                ident.voice_id = v.to_string();
                ident.voice_locked = true;
            }
            if let Some(p) = pinned {
                ident.pinned = p;
            }
            if let Some(prov) = provider.map(|s| s.trim()).filter(|s| !s.is_empty()) {
                ident.provider = Some(prov.to_string());
            }
            ident.last_seen_at_ms = now;
            let stmt = conn.prepare(
                "UPDATE peer_identities \
                 SET call_name = ?1, name_source = ?2, name_locked = ?3, sex = ?4, \
                     voice_id = ?5, voice_locked = ?6, pinned = ?7, provider = ?8, \
                     last_seen_at_ms = ?9 \
                 WHERE canonical_key = ?10",
            )?;
            stmt.bind_text(1, &ident.call_name)?;
            stmt.bind_text(2, &ident.name_source)?;
            stmt.bind_i64(3, if ident.name_locked { 1 } else { 0 })?;
            stmt.bind_opt_text(4, ident.sex.as_deref())?;
            stmt.bind_text(5, &ident.voice_id)?;
            stmt.bind_i64(6, if ident.voice_locked { 1 } else { 0 })?;
            stmt.bind_i64(7, if ident.pinned { 1 } else { 0 })?;
            stmt.bind_opt_text(8, ident.provider.as_deref())?;
            stmt.bind_i64(9, ident.last_seen_at_ms)?;
            stmt.bind_text(10, &ident.canonical_key)?;
            let _ = stmt.step()?;
            return Ok(ident);
        }

        // Insert brand-new locked identity
        let call_name = new_name
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .unwrap_or("Peer")
            .to_string();
        let voice_id = new_voice.map(|s| s.trim()).unwrap_or("").to_string();
        let voice_locked = !voice_id.is_empty();
        let name_source = if lock_as_user {
            "user_renamed"
        } else {
            "agent_claimed"
        };
        let sex = infer_sex_from_name(&call_name, &[]);
        let avatar_seed = avatar_seed_for(clean_key);
        let is_pinned = pinned.unwrap_or(false);
        let stmt = conn.prepare(
            "INSERT INTO peer_identities \
             (canonical_key, call_name, name_source, name_locked, sex, voice_id, voice_locked, \
              avatar_seed, provider, last_session_title, ephemeral_role, room_id, pinned, \
              created_at_ms, last_seen_at_ms) \
             VALUES (?1, ?2, ?3, 1, ?4, ?5, ?6, ?7, ?8, NULL, NULL, 'main', ?9, ?10, ?11)",
        )?;
        stmt.bind_text(1, clean_key)?;
        stmt.bind_text(2, &call_name)?;
        stmt.bind_text(3, name_source)?;
        stmt.bind_opt_text(4, sex.as_deref())?;
        stmt.bind_text(5, &voice_id)?;
        stmt.bind_i64(6, if voice_locked { 1 } else { 0 })?;
        stmt.bind_text(7, &avatar_seed)?;
        stmt.bind_opt_text(8, provider)?;
        stmt.bind_i64(9, if is_pinned { 1 } else { 0 })?;
        stmt.bind_i64(10, now)?;
        stmt.bind_i64(11, now)?;
        let _ = stmt.step()?;

        Ok(PeerIdentity {
            canonical_key: clean_key.to_string(),
            call_name,
            name_source: name_source.to_string(),
            name_locked: true,
            sex,
            voice_id,
            voice_locked,
            avatar_seed,
            provider: provider.map(|s| s.trim().to_string()).filter(|s| !s.is_empty()),
            last_session_title: None,
            ephemeral_role: None,
            room_id: "main".to_string(),
            pinned: is_pinned,
            created_at_ms: now,
            last_seen_at_ms: now,
        })
    }

    fn key_for_character(conn: &SqliteConn, id_or_alias: &str) -> Result<String, String> {
        let base = id_or_alias.trim().split('#').next().unwrap_or("").trim();
        Ok(Self::resolve_key_locked(conn, base)?.unwrap_or_else(|| base.to_string()))
    }

    /// The picture an AI has: the one the person chose, else the newest.
    fn character_locked(conn: &SqliteConn, id_or_alias: &str) -> Result<Option<String>, String> {
        let key = Self::key_for_character(conn, id_or_alias)?;
        let stmt = conn.prepare(&format!("SELECT character {ITS_CHARACTERS} ORDER BY by_person DESC, chosen_at_ms DESC LIMIT 1"))?;
        stmt.bind_text(1, &key)?;
        Ok(if stmt.step()? { stmt.col_opt_text(0) } else { None })
    }

    pub fn character_of(&self, id_or_alias: &str) -> Option<String> {
        let conn = self.conn.lock().ok()?;
        Self::character_locked(&conn, id_or_alias).ok().flatten()
    }

    /// Gives an AI its picture, "set/name", and no words take it back. It names nobody, so an AI that xdive only sees can
    /// have one too. What the person chose, an AI never changes.
    pub fn set_character(&self, id_or_alias: &str, character: &str, by_person: bool) -> Result<(), String> {
        let character = character.trim();
        let part = |p: &str| !p.is_empty() && !p.starts_with('.') && !p.contains(['/', '\\']);
        let well_written = character.len() <= 200
            && !character.chars().any(char::is_control)
            && character.split_once('/').is_some_and(|(set, name)| part(set) && part(name));
        if !character.is_empty() && !well_written {
            return Err("A character is written set/name, for example flat-cool-animals/fox.".to_string());
        }
        let conn = self.conn.lock().map_err(|_| "identity db mutex poisoned")?;
        let key = Self::key_for_character(&conn, id_or_alias)?;
        if key.is_empty() {
            return Err("set_character requires non-empty id".to_string());
        }
        if !by_person {
            let stmt = conn.prepare(&format!("SELECT 1 {ITS_CHARACTERS} AND by_person = 1"))?;
            stmt.bind_text(1, &key)?;
            if stmt.step()? {
                return Ok(());
            }
        }
        let forget = conn.prepare(&format!("DELETE {ITS_CHARACTERS}"))?;
        forget.bind_text(1, &key)?;
        forget.step()?;
        if !character.is_empty() {
            let keep = conn.prepare("INSERT INTO peer_identity_characters (canonical_key, character, by_person, chosen_at_ms) VALUES (?1, ?2, ?3, ?4)")?;
            keep.bind_text(1, &key)?;
            keep.bind_text(2, character)?;
            keep.bind_i64(3, i64::from(by_person))?;
            keep.bind_i64(4, now_epoch_ms())?;
            keep.step()?;
        }
        Ok(())
    }

    /// Puts `character` on every row of the list that has one.
    pub fn give_characters(&self, rows: &mut [Value]) {
        let Ok(conn) = self.conn.lock() else { return };
        if !matches!(conn.query_i64("SELECT EXISTS(SELECT 1 FROM peer_identity_characters)"), Ok(1)) {
            return;
        }
        for row in rows {
            let key = row["canonical_key"].as_str().or(row["id"].as_str()).unwrap_or("");
            if let Ok(Some(character)) = Self::character_locked(&conn, key) {
                row["character"] = json!(character);
            }
        }
    }

    pub fn list_all(&self) -> Vec<PeerIdentity> {
        let Ok(conn) = self.conn.lock() else {
            return Vec::new();
        };
        let Ok(stmt) = conn.prepare(
            "SELECT canonical_key, call_name, name_source, name_locked, sex, voice_id, \
                    voice_locked, avatar_seed, provider, last_session_title, ephemeral_role, \
                    room_id, pinned, created_at_ms, last_seen_at_ms \
             FROM peer_identities ORDER BY last_seen_at_ms DESC",
        ) else {
            return Vec::new();
        };
        let mut out = Vec::new();
        while let Ok(true) = stmt.step() {
            out.push(PeerIdentity {
                canonical_key: stmt.col_text(0),
                call_name: stmt.col_text(1),
                name_source: stmt.col_text(2),
                name_locked: stmt.col_i64(3) != 0,
                sex: stmt.col_opt_text(4),
                voice_id: stmt.col_text(5),
                voice_locked: stmt.col_i64(6) != 0,
                avatar_seed: stmt.col_text(7),
                provider: stmt.col_opt_text(8),
                last_session_title: stmt.col_opt_text(9),
                ephemeral_role: stmt.col_opt_text(10),
                room_id: stmt.col_text(11),
                pinned: stmt.col_i64(12) != 0,
                created_at_ms: stmt.col_i64(13),
                last_seen_at_ms: stmt.col_i64(14),
            });
        }
        out
    }

    pub fn seats_map_json(&self) -> Value {
        let mut map = serde_json::Map::new();
        for ident in self.list_all() {
            map.insert(
                ident.canonical_key.clone(),
                json!({
                    "name": ident.call_name,
                    "voice": ident.voice_id,
                    "avatar_seed": ident.avatar_seed,
                    "provider": ident.provider,
                    "name_source": ident.name_source,
                    "name_locked": ident.name_locked,
                    "voice_locked": ident.voice_locked,
                    "sex": ident.sex,
                    "pinned": ident.pinned,
                    "last_session_title": ident.last_session_title,
                    "last_seen_at_ms": ident.last_seen_at_ms,
                }),
            );
        }
        Value::Object(map)
    }

    pub fn save_spawned_peer(&self, peer_id: &str, payload: &Value) -> Result<(), String> {
        let conn = self.conn.lock().map_err(|_| "identity db mutex poisoned")?;
        let raw = serde_json::to_string(payload).map_err(|e| format!("serialize peer: {e}"))?;
        let stmt = conn.prepare(
            "INSERT OR REPLACE INTO spawned_peers_store (peer_id, payload_json, updated_at_ms) \
             VALUES (?1, ?2, ?3)",
        )?;
        stmt.bind_text(1, peer_id)?;
        stmt.bind_text(2, &raw)?;
        stmt.bind_i64(3, now_epoch_ms())?;
        let _ = stmt.step()?;
        Ok(())
    }

    pub fn delete_spawned_peer(&self, peer_id: &str) {
        if let Ok(conn) = self.conn.lock() {
            if let Ok(stmt) = conn.prepare("DELETE FROM spawned_peers_store WHERE peer_id = ?1") {
                let _ = stmt.bind_text(1, peer_id);
                let _ = stmt.step();
            }
        }
    }

    pub fn load_spawned_peers(&self) -> Vec<Value> {
        let Ok(conn) = self.conn.lock() else {
            return Vec::new();
        };
        let Ok(stmt) = conn.prepare(
            "SELECT payload_json FROM spawned_peers_store ORDER BY updated_at_ms ASC",
        ) else {
            return Vec::new();
        };
        let mut out = Vec::new();
        while let Ok(true) = stmt.step() {
            if let Ok(mut v) = serde_json::from_str::<Value>(&stmt.col_text(0)) {
                // The name this Mac's own voice was saved under until Dec 2026.
                if matches!(v["provider"].as_str(), Some("local" | "xdive"))
                    && matches!(v["name"].as_str(), Some("Cascaded Local" | "Local voice"))
                {
                    v["name"] = "xdive".into();
                }
                out.push(v);
            }
        }
        out
    }

    /// Says when a chat began, for a test that can't wait for the clock.
    #[cfg(test)]
    pub(crate) fn began(&self, key: &str, at_ms: i64) {
        self.conn.lock().unwrap().exec_batch(&format!("UPDATE peer_identities SET created_at_ms = {at_ms} WHERE canonical_key = '{key}'")).unwrap();
    }

    /// Says when a chat was last there, for a test that can't wait for the clock.
    #[cfg(test)]
    pub(crate) fn was_seen(&self, key: &str, at_ms: i64) {
        self.conn.lock().unwrap().exec_batch(&format!("UPDATE peer_identities SET last_seen_at_ms = {at_ms} WHERE canonical_key = '{key}'")).unwrap();
    }

    /// Whom the person counts on, in their order. `how`: "picked" or "pinned".
    pub fn save_counted_on(&self, how: &str, who: &[impl serde::Serialize]) {
        let Ok(conn) = self.conn.lock() else { return };
        let saved = Self::together(&conn, || {
            let gone = conn.prepare("DELETE FROM counted_on WHERE how = ?1")?;
            gone.bind_text(1, how)?;
            gone.step()?;
            for (place, one) in who.iter().enumerate() {
                let stmt = conn.prepare("INSERT INTO counted_on (how, place, payload_json) VALUES (?1, ?2, ?3)")?;
                stmt.bind_text(1, how)?;
                stmt.bind_i64(2, place as i64)?;
                stmt.bind_text(3, &serde_json::to_string(one).map_err(|e| e.to_string())?)?;
                stmt.step()?;
            }
            Ok(())
        });
        if let Err(problem) = saved {
            eprintln!("xdive-daemon: whom the person {how} isn't saved: {problem}");
        }
    }

    pub fn load_counted_on(&self, how: &str) -> Vec<Value> {
        let Ok(conn) = self.conn.lock() else { return Vec::new() };
        let Ok(stmt) = conn.prepare("SELECT payload_json FROM counted_on WHERE how = ?1 ORDER BY place") else { return Vec::new() };
        let mut out = Vec::new();
        if stmt.bind_text(1, how).is_ok() {
            while let Ok(true) = stmt.step() {
                out.extend(serde_json::from_str::<Value>(&stmt.col_text(0)).ok());
            }
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_voices() -> Vec<VoiceChoice> {
        vec![
            VoiceChoice { id: "record:voice:kokoro-af_alloy".into(), sex: Some("female".into()) },
            VoiceChoice { id: "record:voice:kokoro-af_bella".into(), sex: Some("female".into()) },
            VoiceChoice { id: "record:voice:kokoro-am_liam".into(), sex: Some("male".into()) },
        ]
    }

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "xdive-identities-test-{tag}-{}-{}",
            std::process::id(),
            now_epoch_ms()
        ));
        let _ = fs::create_dir_all(&dir);
        dir
    }

    #[test]
    fn an_ai_whose_voice_is_gone_gets_another_one_and_keeps_that() {
        let store = IdentityStore::open_in_memory().unwrap();
        let comes = |voices: &[&str]| {
            let voices = voices.iter().map(|id| VoiceChoice { id: id.to_string(), sex: Some("female".into()) }).collect();
            store.resolve_or_assign(ResolveIdentityReq { canonical_key: "session:one".into(), voices, ..Default::default() }).unwrap().voice_id
        };
        assert_eq!(comes(&["kokoro-af_bella"]), "kokoro-af_bella");
        assert_eq!(comes(&["kokoro-af_nova", "KOKORO-af_bella"]), "kokoro-af_bella", "it is still offered");
        assert_eq!(comes(&[]), "kokoro-af_bella", "nobody says what is offered");
        assert_eq!(comes(&["kokoro-af_nova"]), "kokoro-af_nova");
        assert_eq!(comes(&["kokoro-af_bella", "kokoro-af_nova"]), "kokoro-af_nova", "it keeps the new one");
    }

    #[test]
    fn t3_and_antigravity_aliases_merge_to_one_canonical_identity() {
        let store = IdentityStore::open_in_memory().unwrap();
        let agy_key = "agy:7540c7ed-33d6-49d5-afe5-806169cb5839";
        let t3_key = "t3:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d";

        let id1 = store
            .resolve_or_assign(ResolveIdentityReq {
                canonical_key: agy_key.into(),
                provider: Some("antigravity".into()),
                favorites: vec![FavoriteName { name: "Robbie".into(), sex: Some("male".into()) }],
                voices: sample_voices(),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(id1.call_name, "Robbie");

        // Link T3 thread <-> Antigravity conversation
        let winner = store.register_alias(t3_key, agy_key, "t3_agy_pair").unwrap();
        assert_eq!(winner, agy_key);

        let id2 = store
            .resolve_or_assign(ResolveIdentityReq {
                canonical_key: t3_key.into(),
                provider: Some("t3-code".into()),
                session_title: Some("neon lead for lots of stuff".into()),
                voices: sample_voices(),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(id2.canonical_key, id1.canonical_key);
        assert_eq!(id2.call_name, "Robbie");
        assert_eq!(id2.avatar_seed, id1.avatar_seed);
        assert_eq!(id2.voice_id, id1.voice_id);
        assert_eq!(id2.last_session_title.as_deref(), Some("neon lead for lots of stuff"));
    }

    #[test]
    fn rename_locks_identity_and_survives_three_restarts_preserving_seed_and_voice() {
        let dir = temp_dir("restart");
        let key = "agy:cbdb54c2-1111-2222-3333-444444444444";
        let initial = {
            let store = IdentityStore::open(&dir).unwrap();
            let assigned = store
                .resolve_or_assign(ResolveIdentityReq {
                    canonical_key: key.into(),
                    provider: Some("antigravity".into()),
                    favorites: vec![FavoriteName { name: "Emma".into(), sex: Some("female".into()) }],
                    voices: sample_voices(),
                    ..Default::default()
                })
                .unwrap();
            let renamed = store
                .rename_identity(key, Some("Elena"), None, Some(true), None, true)
                .unwrap();
            assert_eq!(renamed.call_name, "Elena");
            assert!(renamed.name_locked);
            assert_eq!(renamed.name_source, "user_renamed");
            assert_eq!(renamed.avatar_seed, assigned.avatar_seed);
            assert_eq!(renamed.voice_id, assigned.voice_id);
            renamed
        };

        for _ in 0..3 {
            let reopened = IdentityStore::open(&dir).unwrap();
            let got = reopened
                .resolve_or_assign(ResolveIdentityReq {
                    canonical_key: key.into(),
                    explicit_name: Some("AttemptedOverwrite".into()),
                    voices: sample_voices(),
                    ..Default::default()
                })
                .unwrap();
            assert_eq!(got.call_name, "Elena");
            assert!(got.name_locked);
            assert_eq!(got.avatar_seed, initial.avatar_seed);
            assert_eq!(got.voice_id, initial.voice_id);
            assert!(got.pinned);
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn female_call_name_gets_female_voice_and_migrates_legacy_seats_without_blocking_favorites() {
        let dir = temp_dir("migrate");
        let seats_path = dir.join("seats.json");
        let mut legacy = serde_json::Map::new();
        // Occupy "Emma" in legacy seats (unlocked historical seat)
        legacy.insert(
            "session:00000001-1111-2222-3333-444444444444".into(),
            json!({"name": "Emma", "voice": "record:voice:kokoro-am_liam", "provider": "antigravity"}),
        );
        // Occupy both female voices on other live seats
        legacy.insert(
            "session:00000002-1111-2222-3333-444444444444".into(),
            json!({"name": "Lisa", "voice": "record:voice:kokoro-af_alloy"}),
        );
        legacy.insert(
            "session:00000003-1111-2222-3333-444444444444".into(),
            json!({"name": "Nora", "voice": "record:voice:kokoro-af_bella"}),
        );
        fs::write(&seats_path, Value::Object(legacy).to_string()).unwrap();

        let store = IdentityStore::open(&dir).unwrap();
        let live = vec![
            "session:00000002-1111-2222-3333-444444444444".to_string(),
            "session:00000003-1111-2222-3333-444444444444".to_string(),
        ];
        let assigned = store
            .resolve_or_assign(ResolveIdentityReq {
                canonical_key: "agy:99999999-1111-2222-3333-444444444444".into(),
                favorites: vec![FavoriteName { name: "Emma".into(), sex: Some("female".into()) }],
                voices: sample_voices(),
                live_keys: live,
                ..Default::default()
            })
            .unwrap();
        // Unblocked favorite "Emma" reclaimed from stale legacy seat
        assert_eq!(assigned.call_name, "Emma");
        // Sex-first voice parity: MUST get a female voice, never kokoro-am_liam!
        assert!(
            assigned.voice_id.contains("af_"),
            "female name Emma must get female voice, got {}",
            assigned.voice_id
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_name_made_from_the_words_of_a_chat_is_given_up_once() {
        let dir = temp_dir("words");
        let key = |n: u8| format!("session:0000000{n}-1111-2222-3333-444444444444");
        let seats = json!({ key(1): { "name": "Wave Web" }, key(2): { "name": "Nora" }, key(3): { "name": "What", "name_source": "renamed" } });
        fs::write(dir.join("seats.json"), seats.to_string()).unwrap();
        let store = IdentityStore::open(&dir).unwrap();
        let name = |n: u8| store.resolve_or_assign(ResolveIdentityReq { canonical_key: key(n), ..Default::default() }).unwrap().call_name;
        let new = name(1);
        assert!(embedded_human_names().iter().any(|human| human.name == new), "{new}");
        assert_eq!((name(1), name(2), name(3)), (new, "Nora".to_string(), "What".to_string()));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn nobody_gets_the_name_of_somebody_who_is_here() {
        let store = IdentityStore::open_in_memory().unwrap();
        let liked = vec![FavoriteName { name: "Zelda".into(), sex: None }];
        let long_ago = now_epoch_ms() - 40 * 86_400_000;
        let old = store.resolve_or_assign(ResolveIdentityReq { canonical_key: "t3:old".into(), favorites: liked.clone(), now_ms: Some(long_ago), ..Default::default() }).unwrap();
        assert_eq!(old.call_name, "Zelda");
        let new = |key: &str, here: &[&str]| {
            let live_keys = here.iter().map(|key| key.to_string()).collect();
            store.resolve_or_assign(ResolveIdentityReq { canonical_key: key.into(), favorites: liked.clone(), live_keys, ..Default::default() }).unwrap().call_name
        };
        assert_ne!(new("t3:new", &["t3:old"]), "Zelda", "it connected long ago and is still here");
        assert_eq!(new("t3:newer", &[]), "Zelda", "nobody by that name is here any more");
    }

    #[test]
    fn no_ai_is_called_like_the_person() {
        let new = |people: &[&str], liked: &[&str]| {
            let people = people.iter().map(|name| name.to_string()).collect();
            let favorites = liked.iter().map(|name| FavoriteName { name: name.to_string(), sex: None }).collect();
            let store = IdentityStore::open_in_memory().unwrap();
            store.resolve_or_assign(ResolveIdentityReq { canonical_key: "t3:new".into(), people, favorites, ..Default::default() }).unwrap().call_name
        };
        let name = new(&[], &[]);
        let next = new(&[&format!("{} Rivera", name.to_uppercase()), "  "], &[]);
        assert_ne!(next, name);
        assert!(embedded_human_names().iter().any(|one| one.name == next), "{next}");
        assert_eq!(new(&["Sam Rivera"], &["Sam", "Zelda"]), "Zelda");
    }

    #[test]
    fn a_made_up_name_is_made_of_ordinary_ones_and_nobody_shares_it() {
        let all: HashSet<String> = (0..3_000).fold(HashSet::new(), |mut all, n| {
            let name = made_up_name(&format!("a:{n}"), |name| (!all.contains(name)).then_some(i64::MIN));
            assert!(name.starts_with(char::is_uppercase) && name.is_ascii() && all.insert(name.to_lowercase()), "{name}");
            all
        });
        let sounds_like_one = all.iter().filter(|name| name.len() <= 9).count();
        assert!(sounds_like_one > 2_000, "short ones first: {sounds_like_one}");
        let first = made_up_name("b", |_| Some(i64::MIN));
        assert_eq!(first, made_up_name("b", |_| Some(i64::MIN)), "the same on every computer");
        let last = made_up_name("c", |name| Some(if name == first.to_lowercase() { 1 } else { 2 }));
        assert_eq!(last, first, "once all of them were used it's the one that rested longest");
    }

    #[test]
    fn real_names_do_not_run_out() {
        let store = IdentityStore::open_in_memory().unwrap();
        let name = |key: String, now: i64| store.resolve_or_assign(ResolveIdentityReq { canonical_key: key, now_ms: Some(now), ..Default::default() }).unwrap().call_name;
        let (start, all) = (1_800_000_000_000, embedded_human_names().len());
        assert!(all >= 350, "{all}");
        let names: HashSet<String> = (0..all).map(|n| name(format!("a:{n}"), start)).collect();
        assert_eq!(names.len(), all, "nobody shares a name while there are free ones");
        assert!(!names.contains(&name("b:1".into(), start)), "all of them were used just now");
        assert!(names.contains(&name("b:2".into(), start + 2 * A_NAME_RESTS_MS)));
    }

    #[test]
    fn a_voice_saved_under_its_old_name_shows_the_current_one() {
        let store = IdentityStore::open_in_memory().unwrap();
        store.save_spawned_peer("a", &json!({ "name": "Cascaded Local", "provider": "local" })).unwrap();
        store.save_spawned_peer("b", &json!({ "name": "Maya", "provider": "local" })).unwrap();
        store.save_spawned_peer("c", &json!({ "name": "Local voice", "provider": "local" })).unwrap();
        let names: Vec<Value> = store.load_spawned_peers().iter().map(|p| p["name"].clone()).collect();
        assert!(names.iter().filter(|name| **name == "xdive").count() == 2 && names.contains(&json!("Maya")), "{names:?}");
    }
}
