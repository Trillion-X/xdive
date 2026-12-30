//! Durable canonical peer identity store (`~/.xdive/identities.sqlite`, WAL-mode).
//!
//! Single source of truth for peer call-names, cross-harness alias graphs
//! (`t3:<tid>` <-> `agy:<cid>` <-> `claude:<sid>` <-> `codex:<tid>` <-> `session:<uuid>`),
//! the voice each has with each engine that speaks, immutable user renames (`name_locked = 1`), and persisted spawned peers.
//! Uses zero extra Cargo dependencies by linking directly against system `libsqlite3`.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use crate::voice::traits::{from_language, language as language_of, sex};
use std::collections::HashMap;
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
    #[cfg(test)]
    asked: std::cell::Cell<usize>,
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
        Ok(Self {
            raw,
            #[cfg(test)]
            asked: Default::default(),
        })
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
        #[cfg(test)]
        self.asked.set(self.asked.get() + 1);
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

    /// A statement that writes, with its values in the order of their numbers.
    fn write(&self, sql: &str, values: &[&dyn Put]) -> Result<(), String> {
        let stmt = self.prepare(sql)?;
        for (at, value) in (1..).zip(values) {
            value.put(&stmt, at)?;
        }
        stmt.step().map(drop)
    }

    fn query_i64(&self, sql: &str) -> Result<i64, String> {
        let stmt = self.prepare(sql)?;
        match stmt.step()? {
            true => Ok(stmt.col_i64(0)),
            false => Ok(0),
        }
    }
}

/// What a statement can be given.
trait Put {
    fn put(&self, stmt: &SqliteStmt, at: c_int) -> Result<(), String>;
}
impl Put for &str { fn put(&self, stmt: &SqliteStmt, at: c_int) -> Result<(), String> { stmt.bind_text(at, self) } }
impl Put for String { fn put(&self, stmt: &SqliteStmt, at: c_int) -> Result<(), String> { stmt.bind_text(at, self) } }
impl<T: AsRef<str>> Put for Option<T> { fn put(&self, stmt: &SqliteStmt, at: c_int) -> Result<(), String> { stmt.bind_opt_text(at, self.as_ref().map(AsRef::as_ref)) } }
impl Put for i64 { fn put(&self, stmt: &SqliteStmt, at: c_int) -> Result<(), String> { stmt.bind_i64(at, *self) } }
impl Put for bool { fn put(&self, stmt: &SqliteStmt, at: c_int) -> Result<(), String> { stmt.bind_i64(at, i64::from(*self)) } }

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
    pub avatar_seed: String,
    pub provider: Option<String>,
    pub last_session_title: Option<String>,
    pub ephemeral_role: Option<String>,
    pub room_id: String,
    pub pinned: bool,
    pub created_at_ms: i64,
    pub last_seen_at_ms: i64,
}

/// The voice an AI speaks with now, and whether the person chose it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ItsVoice {
    pub id: String,
    pub by_person: bool,
    /// It has none of its own with this engine, and this one is from its next line on.
    becomes_own: Option<String>,
}

/// A change in what the person hears for one choice.
#[derive(Debug, PartialEq, Eq)]
pub struct VoiceSubstitution {
    voice: String,
    pub active: bool,
}

/// A voice an AI has.
struct Has {
    id: String,
    by_person: bool,
    /// `''` is from an older xdive, which doesn't say with which engine.
    engine: String,
    /// The person knows that they hear another one.
    is_told: bool,
    since_ms: i64,
    /// Which of its names it was given to.
    name: String,
}

impl Has {
    fn is_from_before(&self) -> bool {
        self.engine.is_empty()
    }
}

/// What the voices of some AIs are decided by, read once for all of them.
struct Known {
    has: HashMap<String, Vec<Has>>,
    who: HashMap<String, PeerIdentity>,
    heard: Vec<Heard>,
    /// What each engine said about its voices, and how many AIs have each voice, once somebody needs a new one.
    said: HashMap<String, Vec<Value>>,
    used: Option<HashMap<String, usize>>,
}

/// Everybody who was heard out loud within this time is in one conversation.
const ONE_CONVERSATION_MS: i64 = 3_600_000;

/// The voice somebody was heard with last, for each engine. `''` is xdive itself.
#[derive(Clone)]
struct Heard {
    key: String,
    engine: String,
    voice: String,
    by_person: bool,
    since_ms: i64,
    last_ms: i64,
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
    pub live_keys: Vec<String>,
    /// What the people here are called. No AI gets the first name of one of them.
    pub people: Vec<String>,
    pub now_ms: Option<i64>,
}

fn now_unix_ms() -> i64 {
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

/// The voice of these that is closest to who an AI is: first one that none of the `others` is heard with, then its language, then its
/// sex, then the one it was heard with last, then the one the fewest have. What is still equal is decided by its key, so it's the same
/// every time.
fn closest_voice<'a>(offered: &'a [Value], (sex, language): (Option<&str>, Option<&str>), last: Option<&str>, others: &HashMap<&str, usize>, used: &HashMap<String, usize>, key: &str) -> Option<&'a str> {
    let start = fnv1a_64(key.as_bytes()) as usize % offered.len().max(1);
    let far = |(at, voice): &(usize, &'a Value)| {
        let id = voice["id"].as_str().unwrap_or_default();
        let other_sex = match (sex, voice["sex"].as_str()) {
            (Some(its), Some(is)) => if its.eq_ignore_ascii_case(is) { 0 } else { 2 },
            (Some(_), None) => 1,
            (None, _) => 0,
        };
        let (other_language, accent) = from_language(language, voice["language"].as_str());
        let of = |counts: Option<&usize>| counts.copied().unwrap_or(0);
        (of(others.get(id)), other_language, other_sex, last != Some(id), accent, of(used.get(id)), (at + offered.len() - start) % offered.len())
    };
    offered.iter().enumerate().min_by_key(far)?.1["id"].as_str()
}

// ---------------------------------------------------------------------------
// IdentityStore (Single Canonical WAL-mode SQLite Store)
// ---------------------------------------------------------------------------

pub struct IdentityStore {
    conn: Mutex<SqliteConn>,
    db_path: Option<PathBuf>,
    /// Locked after `conn`.
    heard: Mutex<Vec<Heard>>,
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

-- The voice each AI has with each engine that speaks: its own, and beside it the one the person chose. An older xdive has one voice for
-- all of them, in `peer_identities`. It stands here with the engine '', and belongs to whoever offers it. No foreign key: when two become
-- one, an older xdive deletes one of them, and what was chosen for that one has to stay.
CREATE TABLE IF NOT EXISTS peer_voices (
    canonical_key      TEXT NOT NULL,
    engine             TEXT NOT NULL,
    by_person          INTEGER NOT NULL,
    voice_id           TEXT NOT NULL,
    since_ms           INTEGER NOT NULL,
    is_told            INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (canonical_key, engine, by_person)
);

-- These also run while an older xdive writes here, so what it changes counts afterwards. `voice_locked` is 2 when this xdive wrote the
-- voice there: an older one takes that as chosen, and here it stands with its engine already.
CREATE TRIGGER IF NOT EXISTS an_older_xdive_changed_a_voice AFTER UPDATE OF voice_id, voice_locked ON peer_identities
WHEN NEW.voice_id <> '' AND NEW.voice_locked < 2 AND (NEW.voice_id <> OLD.voice_id OR NEW.voice_locked <> MIN(OLD.voice_locked, 1))
BEGIN
    -- When the statement outside has an OR rule, that one counts in here and not ours, so this does without.
    DELETE FROM peer_voices WHERE canonical_key = NEW.canonical_key AND engine = '' AND by_person = NEW.voice_locked;
    INSERT INTO peer_voices (canonical_key, engine, by_person, voice_id, since_ms)
        VALUES (NEW.canonical_key, '', NEW.voice_locked, NEW.voice_id, CAST(ROUND((julianday('now') - 2440587.5) * 86400000) AS INTEGER));
END;
CREATE TRIGGER IF NOT EXISTS an_older_xdive_met_somebody AFTER INSERT ON peer_identities WHEN NEW.voice_id <> ''
BEGIN
    INSERT INTO peer_voices (canonical_key, engine, by_person, voice_id, since_ms) SELECT NEW.canonical_key, '', NEW.voice_locked, NEW.voice_id, 0
        WHERE NOT EXISTS (SELECT 1 FROM peer_voices WHERE canonical_key = NEW.canonical_key AND engine = '' AND by_person = NEW.voice_locked);
END;
-- No version has an OR rule where it changes a key, so ours counts in these two.
CREATE TRIGGER IF NOT EXISTS voices_follow_the_key AFTER UPDATE OF canonical_key ON peer_identities
BEGIN
    UPDATE OR REPLACE peer_voices SET canonical_key = NEW.canonical_key WHERE canonical_key = OLD.canonical_key;
END;
-- The next AI sits on the same seat, so all voices leave it with the one that sat there. Its connection, which always has a name here, says
-- who that is. Whoever has a voice of its own already keeps it, and of two that were chosen the newer one stays. An older xdive takes the
-- one that was chosen in the seat, and when it writes that down itself, right after this, it's nothing new.
CREATE TRIGGER IF NOT EXISTS voices_leave_the_seat AFTER UPDATE OF canonical_key ON peer_identity_aliases
WHEN OLD.canonical_key LIKE 'seat:%' AND NEW.canonical_key <> OLD.canonical_key
BEGIN
    DELETE FROM peer_voices WHERE canonical_key = OLD.canonical_key AND EXISTS (SELECT 1 FROM peer_voices AS its WHERE its.by_person = peer_voices.by_person
        AND (its.canonical_key = NEW.canonical_key OR its.canonical_key IN (SELECT alias_key FROM peer_identity_aliases WHERE canonical_key = NEW.canonical_key))
        AND CASE its.by_person WHEN 0 THEN peer_voices.engine IN ('', its.engine) ELSE its.engine = peer_voices.engine AND its.since_ms > peer_voices.since_ms END);
    UPDATE OR REPLACE peer_voices SET canonical_key = NEW.canonical_key WHERE canonical_key = OLD.canonical_key;
    UPDATE peer_identities SET voice_locked = 2, voice_id = (SELECT voice_id FROM peer_identities WHERE canonical_key = OLD.canonical_key)
        WHERE canonical_key = NEW.canonical_key AND EXISTS (SELECT 1 FROM peer_identities WHERE canonical_key = OLD.canonical_key AND voice_locked > 0);
END;

-- What each engine said last about its voices.
CREATE TABLE IF NOT EXISTS engine_voices (
    engine             TEXT PRIMARY KEY,
    voices_json        TEXT NOT NULL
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

/// What stood in `peer_identities` before the triggers did. It's the oldest, so an AI has that voice again also when this only works at a
/// later start.
const VOICES_FROM_BEFORE: &str = "INSERT OR IGNORE INTO peer_voices (canonical_key, engine, by_person, voice_id, since_ms) \
    SELECT canonical_key, '', voice_locked, voice_id, 0 FROM peer_identities WHERE voice_id <> '' AND voice_locked < 2";

/// What an AI was given stands under its own key, and under every key that was merged into it.
const ITS_KEYS: &str = "(canonical_key = ?1 OR canonical_key IN (SELECT alias_key FROM peer_identity_aliases WHERE canonical_key = ?1))";
/// The same for many at once, `?1`: the lasting key of each, with every name it has.
const THEIR_KEYS: &str = "WITH asked(key) AS (SELECT value FROM json_each(?1)), its(key, name) AS (SELECT key, key FROM asked \
    UNION SELECT canonical_key, alias_key FROM peer_identity_aliases WHERE canonical_key IN (SELECT key FROM asked))";

impl IdentityStore {
    pub fn open(data_dir: &Path) -> Result<Self, String> {
        let _ = fs::create_dir_all(data_dir);
        let db_path = data_dir.join(DEFAULT_IDENTITIES_DB_FILENAME);
        let conn = SqliteConn::open(Some(&db_path))?;
        conn.exec_batch(SCHEMA_SQL)?;
        if let Err(problem) = conn.exec_batch(VOICES_FROM_BEFORE) {
            eprintln!("xdive-service: the voices from before stay where they are: {problem}");
        }
        // A connection never comes back after its program ended. A month is far longer than any of them runs.
        conn.exec_batch(&format!("DELETE FROM peer_identity_aliases WHERE alias_key LIKE 'client:mcp%' AND created_at_ms < {}", now_unix_ms() - 30 * 86_400_000))?;
        let store = Self {
            conn: Mutex::new(conn),
            db_path: Some(db_path),
            heard: Mutex::default(),
        };
        let legacy_seats = data_dir.join("seats.json");
        if legacy_seats.is_file() {
            let _ = store.migrate_legacy_seats_if_empty(&legacy_seats);
        }
        if let Err(problem) = store.join_split_threads() {
            eprintln!("xdive-service: split chats will be joined on the next start: {problem}");
        }
        Ok(store)
    }

    pub fn open_in_memory() -> Result<Self, String> {
        let conn = SqliteConn::open(None)?;
        conn.exec_batch(SCHEMA_SQL)?;
        Ok(Self {
            conn: Mutex::new(conn),
            db_path: None,
            heard: Mutex::default(),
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
        let now = now_unix_ms();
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
        Ok(Self::read_identities_locked(conn, &[canonical_key])?.remove(canonical_key))
    }

    fn read_identities_locked(conn: &SqliteConn, keys: &[&str]) -> Result<HashMap<String, PeerIdentity>, String> {
        let stmt = conn.prepare(
            "SELECT canonical_key, call_name, name_source, name_locked, sex, avatar_seed, \
                    provider, last_session_title, ephemeral_role, \
                    room_id, pinned, created_at_ms, last_seen_at_ms \
             FROM peer_identities WHERE canonical_key IN (SELECT value FROM json_each(?1))",
        )?;
        stmt.bind_text(1, &json!(keys).to_string())?;
        let mut all = HashMap::new();
        while stmt.step()? {
            all.insert(stmt.col_text(0), PeerIdentity {
                canonical_key: stmt.col_text(0),
                call_name: stmt.col_text(1),
                name_source: stmt.col_text(2),
                name_locked: stmt.col_i64(3) != 0,
                sex: stmt.col_opt_text(4),
                avatar_seed: stmt.col_text(5),
                provider: stmt.col_opt_text(6),
                last_session_title: stmt.col_opt_text(7),
                ephemeral_role: stmt.col_opt_text(8),
                room_id: stmt.col_text(9),
                pinned: stmt.col_i64(10) != 0,
                created_at_ms: stmt.col_i64(11),
                last_seen_at_ms: stmt.col_i64(12),
            });
        }
        Ok(all)
    }

    fn without_its_part(name: &str) -> &str {
        name.trim().split('#').next().unwrap_or("").trim()
    }

    fn resolve_key_locked(conn: &SqliteConn, raw_key: &str) -> Result<Option<String>, String> {
        Ok(Self::keys_locked(conn, [raw_key])?.remove(raw_key))
    }

    /// The lasting key of each of these that has one, by the name it was asked with. However many they are, the store is asked once.
    fn keys_locked(conn: &SqliteConn, names: impl IntoIterator<Item = impl AsRef<str>>) -> Result<HashMap<String, String>, String> {
        // What each may stand under, and the first that is there counts: its own name, its id with every program, and last with or
        // without `client:`.
        let ways = |name: &str| {
            let base = Self::without_its_part(name);
            let mut ways = vec![base.to_string()];
            if let Some(uuid) = extract_uuid_suffix(base) {
                ways.extend(["t3", "agy", "session", "claude", "codex"].map(|program| format!("{program}:{uuid}")));
            }
            ways.push(base.strip_prefix("client:").map_or_else(|| format!("client:{base}"), String::from));
            (!base.is_empty()).then(|| (name.to_string(), ways))
        };
        let asked: Vec<_> = names.into_iter().filter_map(|name| ways(name.as_ref())).collect();
        let stmt = conn.prepare(
            "SELECT canonical_key, canonical_key FROM peer_identities WHERE canonical_key IN (SELECT value FROM json_each(?1)) \
             UNION ALL SELECT alias_key, canonical_key FROM peer_identity_aliases WHERE alias_key IN (SELECT value FROM json_each(?1))",
        )?;
        stmt.bind_text(1, &json!(asked.iter().flat_map(|(_, ways)| ways).collect::<Vec<_>>()).to_string())?;
        let mut known = HashMap::new();
        while stmt.step()? {
            let (name, key) = (stmt.col_text(0), stmt.col_text(1));
            // A lasting key is never somebody else's name.
            if name == key {
                known.insert(name, key);
            } else {
                known.entry(name).or_insert(key);
            }
        }
        Ok(asked.into_iter().filter_map(|(name, ways)| {
            let (last, first) = ways.split_last()?;
            // The last one only counts as a lasting key.
            let key = first.iter().find_map(|way| known.get(way)).or_else(|| known.get(last).filter(|key| *key == last))?;
            Some((name, key.clone()))
        }).collect())
    }

    /// The lasting key of each of these that has one, by the name it was asked with.
    pub fn keys_of(&self, names: impl IntoIterator<Item = impl AsRef<str>>) -> HashMap<String, String> {
        self.conn.lock().ok().and_then(|conn| Self::keys_locked(&conn, names).ok()).unwrap_or_default()
    }

    pub fn resolve_alias(&self, key: &str) -> Option<String> {
        self.keys_of([key]).remove(key)
    }

    /// Differs after two names became one, so that what holds keys knows when to ask `resolve_alias` again.
    pub fn alias_stamp(&self) -> Option<(i64, i64)> {
        let conn = self.conn.lock().ok()?;
        let stmt = conn.prepare("SELECT COUNT(*), COALESCE(MAX(rowid), 0) FROM peer_identity_aliases").ok()?;
        stmt.step().ok()?.then(|| (stmt.col_i64(0), stmt.col_i64(1)))
    }

    pub fn get_identity(&self, id_or_alias: &str) -> Option<PeerIdentity> {
        self.who_are([id_or_alias]).remove(id_or_alias)
    }

    /// Who each of these is, by the name it was asked with.
    pub fn who_are(&self, names: impl IntoIterator<Item = impl AsRef<str>>) -> HashMap<String, PeerIdentity> {
        let Ok(conn) = self.conn.lock() else { return HashMap::new() };
        let keys = Self::keys_locked(&conn, names).unwrap_or_default();
        let who = Self::read_identities_locked(&conn, &keys.values().map(String::as_str).collect::<Vec<_>>()).unwrap_or_default();
        keys.into_iter().filter_map(|(name, key)| Some((name, who.get(&key)?.clone()))).collect()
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

    /// When two turn out to be one, what the person chose for `from` goes along to `to`: the name, the pin, and the voice an older
    /// xdive looks for there. This one finds it in `peer_voices`, whoever it was chosen for.
    /// `newer` says that it was chosen later.
    fn carry_over(conn: &SqliteConn, from: &PeerIdentity, to: &PeerIdentity, newer: bool) -> Result<(), String> {
        let (theirs, own) = (Self::weight_of_name(from), Self::weight_of_name(to));
        let name = if theirs > own || (newer && theirs == own && theirs > 0) { from } else { to };
        conn.write(
            "UPDATE peer_identities SET voice_id = (SELECT voice_id FROM peer_identities WHERE canonical_key = ?2), voice_locked = 2 \
             WHERE canonical_key = ?1 AND voice_locked = 0 AND EXISTS (SELECT 1 FROM peer_identities WHERE canonical_key = ?2 AND voice_locked > 0)",
            &[&to.canonical_key, &from.canonical_key],
        )?;
        conn.write(
            "UPDATE peer_identities SET call_name = ?1, name_source = ?2, name_locked = ?3, sex = ?4, \
             pinned = ?5, last_session_title = ?6, last_seen_at_ms = ?7 WHERE canonical_key = ?8",
            &[&name.call_name, &name.name_source, &name.name_locked, &name.sex, &(from.pinned || to.pinned),
              &to.last_session_title.as_ref().or(from.last_session_title.as_ref()), &from.last_seen_at_ms.max(to.last_seen_at_ms), &to.canonical_key],
        )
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

    /// Before the host was known, a thread at work got a second name under its own id.
    fn join_split_threads(&self) -> Result<(), String> {
        let conn = self.conn.lock().map_err(|_| "identity db mutex poisoned")?;
        Self::together(&conn, || {
            let mut pairs = Vec::new();
            let find = conn.prepare("SELECT t.canonical_key, s.canonical_key FROM peer_identities t JOIN peer_identities s \
                ON s.canonical_key = 'session:' || substr(t.canonical_key, 4) WHERE t.canonical_key GLOB 't3:?*'")?;
            while find.step()? {
                pairs.push((find.col_text(0), find.col_text(1)));
            }
            for (thread, session) in pairs {
                Self::merge(&conn, &thread, &session, &[], "same_chat")?;
            }
            Ok(())
        })
    }

    fn keep_alias(conn: &SqliteConn, key: &str, alias: &str, kind: &str) -> Result<(), String> {
        conn.write("INSERT OR REPLACE INTO peer_identity_aliases (alias_key, canonical_key, alias_kind, created_at_ms) VALUES (?1, ?2, ?3, ?4)",
                   &[&alias, &key, &kind, &now_unix_ms()])
    }

    fn move_aliases(conn: &SqliteConn, from: &str, to: &str) -> Result<(), String> {
        conn.write("UPDATE peer_identity_aliases SET canonical_key = ?1 WHERE canonical_key = ?2", &[&to, &from])
    }

    /// Two lasting names of one chat. Keep the strongest name, then the one it has had longest.
    fn merge(conn: &SqliteConn, a: &str, b: &str, aliases: &[&str], kind: &str) -> Result<String, String> {
        let read = |key: &str| Self::read_identity_locked(conn, key)?.ok_or_else(|| format!("identity missing for {key}"));
        let (left, right) = (read(a)?, read(b)?);
        let age = |who: &PeerIdentity| (std::cmp::Reverse(Self::weight_of_name(who)), who.created_at_ms);
        let (keep, was) = if age(&left) <= age(&right) { (left, right) } else { (right, left) };
        let key = &keep.canonical_key;
        Self::move_aliases(conn, &was.canonical_key, key)?;
        Self::carry_over(conn, &was, &keep, false)?;
        conn.write("DELETE FROM peer_identities WHERE canonical_key = ?1", &[&was.canonical_key])?;
        // The old key still holds its voices and face.
        Self::keep_alias(conn, key, &was.canonical_key, kind)?;
        for &alias in aliases {
            if alias != a && alias != b {
                Self::keep_alias(conn, key, alias, kind)?;
            }
        }
        Ok(keep.canonical_key)
    }

    pub fn register_alias(&self, canonical_key: &str, alias_key: &str, kind: &str) -> Result<String, String> {
        let (first, other) = (canonical_key.trim(), alias_key.trim());
        if first.is_empty() || other.is_empty() || first == other {
            return Ok(first.to_string());
        }
        let conn = self.conn.lock().map_err(|_| "identity db mutex poisoned")?;
        match (Self::resolve_key_locked(&conn, first)?, Self::resolve_key_locked(&conn, other)?) {
            (Some(a), Some(b)) if a != b => Self::together(&conn, || Self::merge(&conn, &a, &b, &[first, other], kind)),
            (Some(key), Some(_)) => Ok(key),
            (None, None) => Ok(first.to_string()),
            (Some(key), None) => Self::keep_alias(&conn, &key, other, kind).map(|_| key),
            (None, Some(key)) => Self::keep_alias(&conn, &key, first, kind).map(|_| key),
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
        let set = |sql: &str, key: &str| conn.write(sql, &[&key, &seat]);
        let has_a_choice = {
            let stmt = conn.prepare("SELECT 1 FROM peer_voices WHERE canonical_key = ?1 AND by_person = 1")?;
            stmt.bind_text(1, seat)?;
            stmt.step()?
        };
        let key = known.as_deref().unwrap_or(&names[0]);
        // What was heard from its seat was its voice too, so nobody else has that one.
        self.heard.lock().unwrap_or_else(|e| e.into_inner()).iter_mut().filter(|it| it.key == seat).for_each(|it| it.key = key.to_string());
        Self::together(&conn, || {
            // Its connection goes along, so it is found again when xdive starts again, and its voices with it.
            Self::move_aliases(&conn, seat, key)?;
            // Its face goes along too, but never one it gave itself over one the person chose.
            set("UPDATE OR REPLACE peer_identity_characters SET canonical_key = ?1 WHERE canonical_key = ?2 AND (by_person = 1 OR NOT EXISTS \
                (SELECT 1 FROM peer_identity_characters WHERE canonical_key = ?1 AND by_person = 1))", key)?;
            set("DELETE FROM peer_identity_characters WHERE canonical_key = ?2 AND canonical_key <> ?1", key)?;
            let Some(is) = known.as_deref().map(|key| Self::read_identity_locked(&conn, key)).transpose()?.flatten() else {
                return set("UPDATE peer_identities SET canonical_key = ?1 WHERE canonical_key = ?2", key);
            };
            // It was here before, so it is who it was then. What was chosen for it in its seat was meant for it. A seat that
            // nobody touched keeps its name for the next one.
            if !(was.name_locked || has_a_choice || was.pinned) {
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

    /// What an engine said last about its voices. With `''` what all of them said.
    fn voices_said_locked(conn: &SqliteConn, engine: &str) -> Result<Vec<Value>, String> {
        let stmt = conn.prepare("SELECT voices_json FROM engine_voices WHERE engine = ?1 OR ?1 = '' ORDER BY engine")?;
        stmt.bind_text(1, engine)?;
        let mut voices = Vec::new();
        while stmt.step()? {
            voices.extend(serde_json::from_str::<Vec<Value>>(&stmt.col_text(0)).unwrap_or_default());
        }
        Ok(voices)
    }

    pub fn voices_said(&self, engine: &str) -> Vec<Value> {
        self.conn.lock().ok().and_then(|conn| Self::voices_said_locked(&conn, engine).ok()).unwrap_or_default()
    }

    pub fn keep_voices_said(&self, engine: &str, voices: &[Value]) {
        let Ok(conn) = self.conn.lock() else { return };
        if Self::voices_said_locked(&conn, engine).is_ok_and(|before| before == voices) {
            return;
        }
        if let Err(problem) = conn.write("INSERT OR REPLACE INTO engine_voices (engine, voices_json) VALUES (?1, ?2)", &[&engine, &json!(voices).to_string()]) {
            eprintln!("xdive-service: the voices of {engine} are not kept: {problem}");
        }
    }

    fn keep_voice_locked(conn: &SqliteConn, key: &str, engine: &str, voice: &str, by_person: bool) -> Result<(), String> {
        conn.write(
            "INSERT OR REPLACE INTO peer_voices (canonical_key, engine, by_person, voice_id, since_ms) VALUES (?1, ?2, ?3, ?4, ?5)",
            &[&key, &engine, &by_person, &voice, &now_unix_ms()],
        )
    }

    /// The person chose a voice for an AI. It holds with this engine. When that one `speaks_now`, an older xdive speaks with this voice too.
    /// True if this ends a substitution the person was told about.
    pub fn choose_voice(&self, id_or_alias: &str, engine: &str, voice: &str, speaks_now: bool) -> Result<bool, String> {
        let conn = self.conn.lock().map_err(|_| "identity db mutex poisoned")?;
        let key = Self::resolve_key_locked(&conn, id_or_alias)?.ok_or("nobody has that id")?;
        Self::together(&conn, || {
            let previous = Self::voices_it_has(&conn, &key, engine)?.into_iter().find(|v| v.by_person);
            let same = previous.as_ref().is_some_and(|v| v.id == voice && !v.is_from_before());
            if !same {
                Self::keep_voice_locked(&conn, &key, engine, voice, true)?;
            }
            conn.write("UPDATE peer_identities SET voice_id = ?2, voice_locked = 2 WHERE canonical_key = ?1 AND ?3", &[&key, &voice, &speaks_now])?;
            Ok(!same && previous.is_some_and(|v| v.is_told))
        })
    }

    /// A prior voice choice belongs to its engine. Keep that engine as the
    /// automatic default until the person picks a different one.
    pub(crate) fn has_chosen_voice(&self, engine: &str) -> Result<bool, String> {
        let conn = self.conn.lock().map_err(|_| "identity db mutex poisoned")?;
        let stmt = conn.prepare("SELECT 1 FROM peer_voices WHERE by_person = 1 AND engine IN (?1, '') LIMIT 1")?;
        stmt.bind_text(1, engine)?;
        stmt.step()
    }

    fn voices_it_has(conn: &SqliteConn, key: &str, engine: &str) -> Result<Vec<Has>, String> {
        let mut has = Self::voices_they_have(conn, &[key])?.remove(key).unwrap_or_default();
        has.retain(|has| has.engine == engine || has.is_from_before());
        Ok(has)
    }

    /// The voices each of them has. The first one that is offered counts: of the person's the newest, else of its own the one under
    /// its own key, and of those the oldest. Of two choices from before nobody knows which is newer, so its own key decides there too.
    fn voices_they_have(conn: &SqliteConn, keys: &[&str]) -> Result<HashMap<String, Vec<Has>>, String> {
        let stmt = conn.prepare(&format!("{THEIR_KEYS} SELECT key, voice_id, by_person, engine, is_told, since_ms, name FROM its JOIN peer_voices ON canonical_key = name \
             ORDER BY by_person DESC, by_person = 0 AND name <> key, since_ms * (1 - 2 * by_person), name <> key, peer_voices.rowid * (1 - 2 * by_person)"))?;
        stmt.bind_text(1, &json!(keys).to_string())?;
        let mut all: HashMap<String, Vec<Has>> = HashMap::new();
        while stmt.step()? {
            all.entry(stmt.col_text(0)).or_default().push(Has {
                id: stmt.col_text(1), by_person: stmt.col_i64(2) != 0, engine: stmt.col_text(3), is_told: stmt.col_i64(4) != 0, since_ms: stmt.col_i64(5), name: stmt.col_text(6),
            });
        }
        Ok(all)
    }

    /// The sex and the language that a new voice for it should have: of the voice the person chose, then of its name, then of any voice it has.
    fn sounds_like(conn: &SqliteConn, key: &str, all: &[Has], who: Option<&PeerIdentity>, said: &mut HashMap<String, Vec<Value>>) -> Result<(Option<String>, Option<String>), String> {
        let mut newest: Vec<&Has> = all.iter().collect();
        newest.sort_by_key(|&has| (std::cmp::Reverse((has.by_person, has.since_ms)), &has.engine, has.name != key, &has.name));
        let mut has = Vec::new();
        for Has { id, by_person, engine, .. } in newest {
            if !said.contains_key(engine) {
                said.insert(engine.clone(), Self::voices_said_locked(conn, engine)?);
            }
            let id = json!(id);
            let voice = said[engine].iter().find(|voice| voice["id"] == id).unwrap_or(&id);
            has.push((*by_person, sex(voice).map(String::from), language_of(voice)));
        }
        let chosen = has.iter().filter(|(by_person, ..)| *by_person).find_map(|(_, sex, _)| sex.clone());
        let sex = chosen.or_else(|| who?.sex.clone()).or_else(|| has.iter().find_map(|(_, sex, _)| sex.clone()));
        Ok((sex, has.into_iter().find_map(|(.., language)| language)))
    }

    /// The voices that these would speak with now, with this engine, which offers these voices, to a person who speaks this language.
    pub fn voices_with(&self, engine: &str, offered: &[Value], language: Option<&str>, who: &[String]) -> Result<HashMap<String, ItsVoice>, String> {
        let conn = self.conn.lock().map_err(|_| "identity db mutex poisoned")?;
        self.voices_locked(&conn, engine, offered, language, who)
    }

    /// The voice of the line that `who` says now. If it has none of its own with this engine, it has one from this line on.
    pub fn voice_to_speak(&self, engine: &str, offered: &[Value], language: Option<&str>, who: &str) -> Result<Option<ItsVoice>, String> {
        let conn = self.conn.lock().map_err(|_| "identity db mutex poisoned")?;
        let its = self.voices_locked(&conn, engine, offered, language, &[who.to_string()])?.remove(who);
        if let Some(own) = its.as_ref().and_then(|its| its.becomes_own.as_deref()) {
            let key = Self::resolve_key_locked(&conn, who)?.unwrap_or_default();
            if let Err(problem) = Self::keep_voice_locked(&conn, &key, engine, own, false) {
                eprintln!("xdive-service: the voice of {who} with {engine} isn't kept: {problem}");
            }
        }
        Ok(its)
    }

    fn voices_locked(&self, conn: &SqliteConn, engine: &str, offered: &[Value], language: Option<&str>, who: &[String]) -> Result<HashMap<String, ItsVoice>, String> {
        // Everybody who was heard with this engine in this conversation.
        let since = now_unix_ms() - ONE_CONVERSATION_MS;
        let mut heard = self.heard.lock().unwrap_or_else(|e| e.into_inner()).clone();
        heard.retain(|it| it.engine == engine && it.last_ms > since);
        let keys = Self::keys_locked(conn, who.iter().chain(heard.iter().map(|it| &it.key)))?;
        for it in &mut heard {
            // Two may have turned out to be one.
            it.key = keys.get(&it.key).cloned().unwrap_or_default();
        }
        let theirs: Vec<&str> = who.iter().filter_map(|name| keys.get(name)).map(String::as_str).collect();
        let (has, are) = (Self::voices_they_have(conn, &theirs)?, Self::read_identities_locked(conn, &theirs)?);
        let mut known = Known { has, who: are, heard, said: HashMap::new(), used: None };
        let mut voices = HashMap::new();
        for name in who {
            let Some(key) = keys.get(name) else { continue };
            if let Some(voice) = Self::voice_now(conn, &mut known, key, engine, offered, language)? {
                voices.insert(name.clone(), voice);
            }
        }
        Ok(voices)
    }

    /// The one place where it's decided in which voice an AI speaks. What the person chose only gives way to an engine that doesn't have
    /// it. Its own voice is chosen for who it is, whoever else is speaking, and stays. While somebody else in this conversation is heard
    /// with that one, or the engine doesn't offer it, another one stands in for it, and nothing is written down.
    fn voice_now(conn: &SqliteConn, known: &mut Known, key: &str, engine: &str, offered: &[Value], language: Option<&str>) -> Result<Option<ItsVoice>, String> {
        let Known { has, who, heard, said, used } = known;
        // Without a list any one counts.
        let offers = |id: &str| if offered.is_empty() { Some(id.to_string()) } else { crate::voice::speaks_with::named(id, offered) };
        let all = has.get(key).map_or(&[][..], Vec::as_slice);
        let has = || all.iter().filter(|has| has.engine == engine || has.is_from_before());
        if let Some(id) = has().filter(|has| has.by_person).find_map(|has| offers(&has.id)) {
            return Ok(Some(ItsVoice { id, by_person: true, becomes_own: None }));
        }
        // One that this xdive chose is no good any more when the person can't understand it and could understand another one.
        let far = |voice: &Value| from_language(language, voice["language"].as_str()).0;
        let is_understood = |id: &str| offered.iter().all(|voice| voice["id"] != id || far(voice) < 2) || offered.iter().all(|voice| far(voice) > 0);
        let its_own = || has().filter(|has| !has.by_person);
        let own = its_own().find_map(|has| offers(&has.id).filter(|id| has.is_from_before() || is_understood(id)));
        let me = heard.iter().find(|it| it.key == key);
        let mut others: HashMap<&str, usize> = HashMap::new();
        for it in heard.iter().filter(|it| it.key != key) {
            // Of two that were heard with the same one, the later one gives way.
            let is_later = me.is_some_and(|me| me.voice == it.voice && !it.by_person && me.since_ms < it.since_ms);
            if !is_later {
                *others.entry(&it.voice).or_default() += 1;
            }
        }
        let is_free = |id: &str| !others.contains_key(id);
        if let Some(id) = own.as_ref().filter(|id| is_free(id)) {
            return Ok(Some(ItsVoice { id: id.clone(), by_person: false, becomes_own: None }));
        }
        let (sex, theirs) = Self::sounds_like(conn, key, all, who.get(key), said)?;
        let closest = |last, others: &HashMap<&str, usize>, used: &HashMap<String, usize>| {
            closest_voice(offered, (sex.as_deref(), language.or(theirs.as_deref())), last, others, used, key).map(String::from)
        };
        let becomes_own = if own.is_some() || its_own().any(|has| !has.is_from_before()) {
            None
        } else {
            let used = match used {
                Some(used) => used,
                None => used.insert(Self::how_many_have(conn, engine)?),
            };
            closest(None, &HashMap::new(), used)
        };
        let stands_in = || closest(me.map(|me| me.voice.as_str()), &others, &HashMap::new());
        let id = match own.or(becomes_own.clone()) {
            Some(own) if is_free(&own) => Some(own),
            // One that somebody else is heard with too is no better than its own.
            Some(own) => stands_in().filter(|id| is_free(id)).or(Some(own)),
            None => stands_in(),
        };
        Ok(id.map(|id| ItsVoice { id, by_person: false, becomes_own }))
    }

    /// Somebody was heard out loud with this voice just now. `''` is xdive itself, and the person picks its voice. Only a change
    /// between the chosen voice and a stand-in is news.
    pub fn was_heard(&self, who: &str, engine: &str, voice: &str) -> Option<VoiceSubstitution> {
        let conn = self.conn.lock().ok()?;
        let key = Self::resolve_key_locked(&conn, who).ok().flatten().unwrap_or_default();
        if key.is_empty() && !who.is_empty() {
            return None;
        }
        let has = Self::voices_it_has(&conn, &key, engine).unwrap_or_default();
        let mut chosen = has.iter().filter(|has| has.by_person);
        let newest = chosen.clone().next();
        let is_chosen = chosen.any(|has| crate::voice::speaks_with::named(&has.id, &[json!({ "id": voice })]).is_some());
        let mut heard = self.heard.lock().unwrap_or_else(|e| e.into_inner());
        let now = now_unix_ms();
        let before = heard.iter().find(|it| it.key == key && it.engine == engine && it.voice == voice && it.last_ms > now - ONE_CONVERSATION_MS);
        // Of two within one millisecond one was first too.
        let since_ms = before.map_or_else(|| heard.iter().map(|it| it.since_ms + 1).fold(now, i64::max), |before| before.since_ms);
        heard.retain(|it| it.last_ms > now - ONE_CONVERSATION_MS && (it.key != key || it.engine != engine));
        heard.push(Heard { by_person: is_chosen || key.is_empty(), key, engine: engine.to_string(), voice: voice.to_string(), since_ms, last_ms: now });
        let active = !is_chosen;
        newest.filter(|v| v.is_told != active).map(|v| VoiceSubstitution { voice: v.id.clone(), active })
    }

    /// Keep the change across restarts, unless the choice changed while the line played.
    pub fn was_told(&self, who: &str, engine: &str, change: &VoiceSubstitution) -> bool {
        let Ok(conn) = self.conn.lock() else { return false };
        let Ok(Some(key)) = Self::resolve_key_locked(&conn, who) else { return false };
        conn.write(&format!("UPDATE peer_voices SET is_told = ?4 WHERE {ITS_KEYS} AND by_person = 1 AND engine IN (?2, '') AND voice_id = ?3 AND is_told <> ?4"),
                   &[&key, &engine, &change.voice, &change.active]).is_ok() && conn.query_i64("SELECT changes()").is_ok_and(|n| n > 0)
    }

    /// Everything that was heard was heard an hour earlier, for a test that can't wait.
    #[cfg(test)]
    pub(crate) fn an_hour_goes_by(&self) {
        self.heard.lock().unwrap().iter_mut().for_each(|it| it.last_ms -= ONE_CONVERSATION_MS);
    }

    /// How many AIs have each voice of an engine.
    fn how_many_have(conn: &SqliteConn, engine: &str) -> Result<HashMap<String, usize>, String> {
        let stmt = conn.prepare("SELECT voice_id, COUNT(*) FROM peer_voices WHERE engine IN (?1, '') GROUP BY voice_id")?;
        stmt.bind_text(1, engine)?;
        let mut have = HashMap::new();
        while stmt.step()? {
            have.insert(stmt.col_text(0), stmt.col_i64(1) as usize);
        }
        Ok(have)
    }

    pub fn resolve_or_assign(&self, req: ResolveIdentityReq) -> Result<PeerIdentity, String> {
        let conn = self.conn.lock().map_err(|_| "identity db mutex poisoned")?;
        let now = req.now_ms.unwrap_or_else(now_unix_ms);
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
                    let _ = conn.write("INSERT OR IGNORE INTO peer_identity_aliases (alias_key, canonical_key, alias_kind, created_at_ms) VALUES (?1, ?2, 'discovered', ?3)", &[alias, &ck, &now]);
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
            if changed {
                conn.write(
                    "UPDATE peer_identities \
                     SET call_name = ?1, name_source = ?2, name_locked = ?3, sex = ?4, \
                         provider = ?5, last_session_title = ?6, last_seen_at_ms = ?7 \
                     WHERE canonical_key = ?8",
                    &[&ident.call_name, &ident.name_source, &ident.name_locked, &ident.sex, &ident.provider, &ident.last_session_title, &ident.last_seen_at_ms, &ident.canonical_key],
                )?;
            }
            return Ok(ident);
        }

        let (call_name, sex, name_source) = Self::pick_name(&conn, &req, &canonical_target, now)?;
        // A name it asked for is its own.
        let name_locked = name_source == "agent_claimed";
        let name_source = name_source.to_string();

        let avatar_seed = avatar_seed_for(&canonical_target);

        conn.write(
            "INSERT INTO peer_identities \
             (canonical_key, call_name, name_source, name_locked, sex, voice_id, voice_locked, \
              avatar_seed, provider, last_session_title, ephemeral_role, room_id, pinned, \
              created_at_ms, last_seen_at_ms) \
             VALUES (?1, ?2, ?3, ?4, ?5, '', 0, ?6, ?7, ?8, NULL, 'main', 0, ?9, ?10)",
            &[&canonical_target, &call_name, &name_source, &name_locked, &sex, &avatar_seed, &req.provider, &req.session_title, &now, &now],
        )?;

        for alias in search_keys.iter().skip(1) {
            if alias != &canonical_target {
                let _ = conn.write("INSERT OR IGNORE INTO peer_identity_aliases (alias_key, canonical_key, alias_kind, created_at_ms) VALUES (?1, ?2, 'initial', ?3)", &[alias, &canonical_target, &now]);
            }
        }

        Ok(PeerIdentity {
            canonical_key: canonical_target,
            call_name,
            name_source,
            name_locked,
            sex,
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
        pinned: Option<bool>,
        provider: Option<&str>,
        lock_as_user: bool,
    ) -> Result<PeerIdentity, String> {
        let conn = self.conn.lock().map_err(|_| "identity db mutex poisoned")?;
        let now = now_unix_ms();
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
            if let Some(p) = pinned {
                ident.pinned = p;
            }
            if let Some(prov) = provider.map(|s| s.trim()).filter(|s| !s.is_empty()) {
                ident.provider = Some(prov.to_string());
            }
            ident.last_seen_at_ms = now;
            conn.write(
                "UPDATE peer_identities \
                 SET call_name = ?1, name_source = ?2, name_locked = ?3, sex = ?4, \
                     pinned = ?5, provider = ?6, last_seen_at_ms = ?7 \
                 WHERE canonical_key = ?8",
                &[&ident.call_name, &ident.name_source, &ident.name_locked, &ident.sex, &ident.pinned, &ident.provider, &ident.last_seen_at_ms, &ident.canonical_key],
            )?;
            return Ok(ident);
        }

        // Insert brand-new locked identity
        let call_name = new_name
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .unwrap_or("Peer")
            .to_string();
        let name_source = if lock_as_user {
            "user_renamed"
        } else {
            "agent_claimed"
        };
        let sex = infer_sex_from_name(&call_name, &[]);
        let avatar_seed = avatar_seed_for(clean_key);
        let is_pinned = pinned.unwrap_or(false);
        conn.write(
            "INSERT INTO peer_identities \
             (canonical_key, call_name, name_source, name_locked, sex, voice_id, voice_locked, \
              avatar_seed, provider, last_session_title, ephemeral_role, room_id, pinned, \
              created_at_ms, last_seen_at_ms) \
             VALUES (?1, ?2, ?3, 1, ?4, '', 0, ?5, ?6, NULL, NULL, 'main', ?7, ?8, ?9)",
            &[&clean_key, &call_name, &name_source, &sex, &avatar_seed, &provider, &is_pinned, &now, &now],
        )?;

        Ok(PeerIdentity {
            canonical_key: clean_key.to_string(),
            call_name,
            name_source: name_source.to_string(),
            name_locked: true,
            sex,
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
        Ok(Self::resolve_key_locked(conn, id_or_alias)?.unwrap_or_else(|| Self::without_its_part(id_or_alias).to_string()))
    }

    /// The picture each of these has, by the name it was asked with: the one the person chose, else the newest.
    fn characters_locked(conn: &SqliteConn, names: &[&str]) -> Result<HashMap<String, String>, String> {
        let keys = Self::keys_locked(conn, names)?;
        let key = |name: &str| keys.get(name).map_or(Self::without_its_part(name), String::as_str).to_string();
        let stmt = conn.prepare(&format!("{THEIR_KEYS} SELECT key, character FROM its JOIN peer_identity_characters ON canonical_key = name \
             ORDER BY by_person DESC, chosen_at_ms DESC, name <> key, name"))?;
        stmt.bind_text(1, &json!(names.iter().map(|name| key(name)).collect::<Vec<_>>()).to_string())?;
        let mut worn = HashMap::new();
        while stmt.step()? {
            worn.entry(stmt.col_text(0)).or_insert(stmt.col_text(1));
        }
        Ok(names.iter().filter_map(|name| Some((name.to_string(), worn.get(&key(name))?.clone()))).collect())
    }

    pub fn character_of(&self, id_or_alias: &str) -> Option<String> {
        let conn = self.conn.lock().ok()?;
        Self::characters_locked(&conn, &[id_or_alias]).ok()?.remove(id_or_alias)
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
            let stmt = conn.prepare(&format!("SELECT 1 FROM peer_identity_characters WHERE {ITS_KEYS} AND by_person = 1"))?;
            stmt.bind_text(1, &key)?;
            if stmt.step()? {
                return Ok(());
            }
        }
        let forget = conn.prepare(&format!("DELETE FROM peer_identity_characters WHERE {ITS_KEYS}"))?;
        forget.bind_text(1, &key)?;
        forget.step()?;
        if !character.is_empty() {
            let keep = conn.prepare("INSERT INTO peer_identity_characters (canonical_key, character, by_person, chosen_at_ms) VALUES (?1, ?2, ?3, ?4)")?;
            keep.bind_text(1, &key)?;
            keep.bind_text(2, character)?;
            keep.bind_i64(3, i64::from(by_person))?;
            keep.bind_i64(4, now_unix_ms())?;
            keep.step()?;
        }
        Ok(())
    }

    /// Puts `character` on every row of the list that has one.
    pub fn give_characters(&self, rows: &mut [Value]) {
        let Ok(conn) = self.conn.lock() else { return };
        fn name(row: &Value) -> &str {
            row["canonical_key"].as_str().or(row["id"].as_str()).unwrap_or("")
        }
        let worn = Self::characters_locked(&conn, &rows.iter().map(name).collect::<Vec<_>>()).unwrap_or_default();
        for row in rows {
            if let Some(character) = worn.get(name(row)) {
                row["character"] = json!(character);
            }
        }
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
        stmt.bind_i64(3, now_unix_ms())?;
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

    /// How many statements it ran so far.
    #[cfg(test)]
    pub(crate) fn times_asked(&self) -> usize {
        self.conn.lock().unwrap().asked.get()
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
            eprintln!("xdive-service: whom the person {how} isn't saved: {problem}");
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
    use std::collections::HashSet;

    /// What two made-up engines offer. The first has many voices, the second few, and its ids are of another kind.
    const MANY: [&str; 7] = ["x-af_ada", "x-af_bea", "x-af_cleo", "x-bf_dora", "x-am_ed", "x-am_finn", "x-bm_gus"];
    const FEW: [&str; 3] = ["en-us-f", "en-us-f2", "en-us-m"];

    fn offers(ids: &[&str]) -> Vec<Value> {
        ids.iter().map(|id| json!({ "id": id, "sex": sex(&json!(id)), "language": language_of(&json!(id)) })).collect()
    }

    fn comes(store: &IdentityStore, key: &str, name: &str) {
        store.resolve_or_assign(ResolveIdentityReq { canonical_key: key.into(), explicit_name: Some(name.into()), ..Default::default() }).unwrap();
    }

    /// What xdive's own engine says of itself on December 28, 2026: thirty ids and nothing else.
    const POKKA: &str = "en-us-f en-us-f2 en-us-m en-us-m2 en-gb-m en-gb-f en-gb-m2 en-gb-m3 en-au-m en-intl-f en-intl-m fr de es es-m it pt ru ru-f ar zh ja ja-f ko ko-f hi hi-m cs uk fa";

    /// The voice it would speak with now, as the list shows it.
    fn shown(store: &IdentityStore, engine: &str, offered: &[Value], key: &str) -> String {
        store.voices_with(engine, offered, None, &[key.to_string()]).unwrap().remove(key).map(|voice| voice.id).unwrap_or_default()
    }

    /// The voice of a line that nobody hears.
    fn voice(store: &IdentityStore, engine: &str, offered: &[Value], key: &str) -> String {
        store.voice_to_speak(engine, offered, None, key).unwrap().map(|voice| voice.id).unwrap_or_default()
    }

    /// Each of them says something out loud, in this order.
    fn say<const N: usize>(store: &IdentityStore, engine: &str, offered: &[Value], who: [&str; N]) -> [String; N] {
        who.map(|key| {
            let voice = voice(store, engine, offered, key);
            store.was_heard(key, engine, &voice);
            voice
        })
    }

    /// Every voice that is written down: whose, whether the person chose it, for which engine and which one.
    fn rows(store: &IdentityStore) -> Vec<String> {
        let conn = store.conn.lock().unwrap();
        let stmt = conn.prepare("SELECT canonical_key || ' ' || by_person || ' ' || engine || ' ' || voice_id FROM peer_voices").unwrap();
        std::iter::from_fn(|| stmt.step().unwrap().then(|| stmt.col_text(0))).collect()
    }

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "xdive-identities-test-{tag}-{}-{}",
            std::process::id(),
            now_unix_ms()
        ));
        let _ = fs::create_dir_all(&dir);
        dir
    }

    #[test]
    fn a_short_list_and_back_leaves_every_own_voice_as_it_was() {
        let store = IdentityStore::open_in_memory().unwrap();
        let (many, keys) = (offers(&MANY), ["a", "b", "c", "d"]);
        for key in keys { comes(&store, key, "Emma"); }
        let own = keys.map(|key| voice(&store, "one", &many, key));
        store.choose_voice("d", "one", MANY[6], true).unwrap();
        for short in [&MANY[4..5], &["default"], &MANY[..1]] {
            let short = offers(short);
            for key in keys {
                assert_eq!(voice(&store, "one", &short, key), short[0]["id"], "it stands in");
            }
            assert_eq!(keys.map(|key| voice(&store, "one", &many, key))[..3], own[..3]);
            assert_eq!(voice(&store, "one", &many, "d"), MANY[6], "the person chose it");
        }
        // For whoever came while the list was short the same one stands in every time as soon as there are some.
        for key in ["e", "f"] {
            comes(&store, key, "Emma");
            assert_eq!(voice(&store, "one", &offers(&["default"]), key), "default");
        }
        let late = ["e", "f"].map(|key| voice(&store, "one", &many, key));
        for n in 0..9 { comes(&store, &format!("new:{n}"), "Emma"); voice(&store, "one", &many, &format!("new:{n}")); }
        assert!(late.iter().all(|id| MANY[..4].contains(&id.as_str())) && ["e", "f"].map(|key| voice(&store, "one", &many, key)) == late, "{late:?}");
        assert_eq!(voice(&store, "one", &[], "a"), own[0], "nobody says what is offered");
        assert_eq!(voice(&store, "one", &offers(&[&own[0].to_uppercase()]), "a"), own[0].to_uppercase(), "it is still offered");
    }

    #[test]
    fn the_list_only_shows_a_voice_and_the_first_line_makes_it_its_own() {
        let store = IdentityStore::open_in_memory().unwrap();
        let many = offers(&MANY);
        comes(&store, "a", "Emma");
        let is = shown(&store, "one", &many, "a");
        assert!(!is.is_empty() && rows(&store).is_empty());
        assert_eq!(voice(&store, "one", &many, "a"), is);
        assert!(rows(&store) == [format!("a 0 one {is}")] && store.heard.lock().unwrap().is_empty());
    }

    #[test]
    fn a_voice_that_cannot_be_written_down_counts_for_now() {
        let store = IdentityStore::open_in_memory().unwrap();
        let many = offers(&MANY);
        for key in ["a", "b"] { comes(&store, key, "Emma"); }
        let has = voice(&store, "one", &many, "a");
        store.conn.lock().unwrap().exec_batch("CREATE TRIGGER full BEFORE INSERT ON peer_voices BEGIN SELECT RAISE(ABORT, 'the disk is full'); END").unwrap();
        let [first, other] = say(&store, "one", &many, ["a", "b"]);
        assert!(first == has && !other.is_empty() && other != has, "{first} {other}");
        assert_eq!(say(&store, "one", &many, ["b"]), [other]);
    }

    #[test]
    fn an_ai_has_one_voice_for_each_engine_and_keeps_it() {
        let dir = temp_dir("each-engine");
        let (many, few) = (offers(&MANY), offers(&FEW));
        let store = IdentityStore::open(&dir).unwrap();
        comes(&store, "session:one", "Emma");
        let [first, second] = [voice(&store, "one", &many, "session:one"), voice(&store, "two", &few, "session:one")];
        assert!(MANY[..4].contains(&first.as_str()) && FEW[..2].contains(&second.as_str()), "a woman's name: {first} {second}");
        store.rename_identity("session:one", Some("Max"), None, None, true).unwrap();
        drop(store);
        for _ in 0..2 {
            let store = IdentityStore::open(&dir).unwrap();
            assert_eq!([voice(&store, "one", &many, "session:one"), voice(&store, "two", &few, "session:one")], [first.clone(), second.clone()]);
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_voice_the_person_chose_holds_with_its_engine_and_is_there_again() {
        let store = IdentityStore::open_in_memory().unwrap();
        let (many, few) = (offers(&MANY), offers(&FEW));
        store.keep_voices_said("one", &many);
        comes(&store, "session:one", "Emma");
        store.choose_voice("session:one", "one", "x-bm_gus", true).unwrap();
        let is = |engine: &str, offered: &[Value]| store.voice_to_speak(engine, offered, None, "session:one").unwrap().map(|voice| (voice.id, voice.by_person)).unwrap();
        assert_eq!(is("one", &many), ("x-bm_gus".into(), true));
        assert_eq!(is("two", &few), ("en-us-m".into(), false), "the closest to a man's voice, whatever its name is");
        // It isn't offered for a while.
        assert_eq!(is("one", &many[..6]).0[..5], *"x-am_");
        assert_eq!(is("one", &many), ("x-bm_gus".into(), true));
    }

    #[test]
    fn a_new_voice_is_close_first_in_language_then_in_sex_then_the_least_used() {
        let store = IdentityStore::open_in_memory().unwrap();
        let first = [json!({ "id": "a", "sex": "female", "language": "en-GB" })];
        let second = [
            json!({ "id": "man", "sex": "male", "language": "en-GB" }),
            json!({ "id": "german", "sex": "female", "language": "de" }),
            json!({ "id": "american", "sex": "female", "language": "en-US" }),
            json!({ "id": "british", "sex": "female", "language": "en-GB" }),
            json!({ "id": "unknown", "language": "en-GB" }),
        ];
        store.keep_voices_said("one", &first);
        for n in 0..5 {
            comes(&store, &format!("session:{n}"), "Emma");
            assert_eq!(voice(&store, "one", &first, &format!("session:{n}")), "a");
        }
        let two = |offered: &[Value], n: usize| voice(&store, "two", offered, &format!("session:{n}"));
        assert_eq!([two(&second, 0), two(&second, 1)], ["british", "british"], "the language counts more than how many have it");
        assert_eq!(two(&second[..2], 2), "man", "a voice of the other sex can be understood");
        assert_eq!(two(&[second[4].clone(), second[0].clone()], 3), "unknown", "it may be a woman, the other one is none");
        // What the person speaks counts before what it spoke with another engine.
        let german = store.voice_to_speak("two", &second, Some("de-DE"), "session:4").unwrap().unwrap();
        assert_eq!(german.id, "german");
        // Nobody has said anything about the language: whoever is used least.
        let both = ["f1", "f2"].map(|id| json!({ "id": id, "sex": "female" }));
        for n in 0..6 {
            comes(&store, &format!("has:{n}"), "Emma");
            store.choose_voice(&format!("has:{n}"), "three", "f1", true).unwrap();
        }
        for n in 0..6 {
            comes(&store, &format!("new:{n}"), "Emma");
            assert_eq!(voice(&store, "three", &both, &format!("new:{n}")), "f2");
        }
        comes(&store, "session:max", "Max");
        assert!(!voice(&store, "three", &both, "session:max").is_empty(), "one of the other sex is better than none");
    }

    #[test]
    fn few_voices_are_spread_evenly_and_nobody_shares_one_while_another_is_free() {
        let few = offers(&FEW);
        let spread = || {
            let store = IdentityStore::open_in_memory().unwrap();
            let keys: Vec<String> = (0..8).map(|n| format!("session:{n}")).collect();
            for key in &keys { comes(&store, key, "Emma"); }
            let say_all = || keys.iter().flat_map(|key| say(&store, "two", &few, [key.as_str()])).collect::<Vec<_>>();
            let once = say_all();
            assert_eq!(say_all(), once, "nobody moves when nothing is free");
            store.an_hour_goes_by();
            (once, keys.iter().map(|key| shown(&store, "two", &few, key)).collect::<Vec<_>>())
        };
        let (together, alone) = spread();
        assert_eq!(together[..3].iter().collect::<HashSet<_>>().len(), 3, "the third one speaks with the man's voice: {together:?}");
        assert_eq!(FEW.map(|id| alone.iter().filter(|voice| *voice == id).count()), [4, 4, 0], "{alone:?}");
        assert_eq!(spread(), (together, alone));
    }

    #[test]
    fn a_list_that_is_only_half_there_changes_nobodys_voice() {
        let store = IdentityStore::open_in_memory().unwrap();
        let (many, keys) = (offers(&MANY), ["a", "b"]);
        for key in keys { comes(&store, key, "Emma"); }
        let own = keys.map(|key| voice(&store, "one", &many[..2], key));
        for _ in 0..2 {
            let instead = keys.map(|key| voice(&store, "one", &many[2..], key));
            assert!(instead.iter().all(|id| MANY[2..4].contains(&id.as_str())), "a woman's voice: {instead:?}");
            comes(&store, "new", "Emma");
            voice(&store, "one", &many[2..], "new");
            assert_eq!(keys.map(|key| voice(&store, "one", &many[2..], key)), instead, "the same one for the same list");
        }
        assert_eq!(keys.map(|key| voice(&store, "one", &many, key)), own);
        assert_eq!(rows(&store).iter().filter(|row| row.starts_with("a ")).count(), 1);
    }

    #[test]
    fn a_voice_the_person_cannot_understand_is_away_unless_it_was_given_before() {
        let store = IdentityStore::open_in_memory().unwrap();
        let both = offers(&["ja-f", "en-us-f", "en-us-m"]);
        for key in ["a", "before", "chosen"] { comes(&store, key, "Emma"); }
        let is = |language: &str, offered: &[Value], key: &str| store.voice_to_speak("one", offered, Some(language), key).unwrap().unwrap().id;
        assert_eq!(is("ja", &both, "a"), "ja-f");
        assert_eq!([is("en-GB", &both, "a"), is("en-GB", &both[..1], "a"), is("ja", &both, "a")], ["en-us-f", "ja-f", "ja-f"], "it keeps its own");
        store.conn.lock().unwrap().exec_batch("UPDATE peer_identities SET voice_id = 'ja-f' WHERE canonical_key = 'before'").unwrap();
        store.choose_voice("chosen", "one", "ja-f", true).unwrap();
        assert_eq!(["before", "chosen"].map(|key| is("en", &both, key)), ["ja-f"; 2]);
    }

    /// The voice an older xdive finds for somebody, and whether it takes it as chosen by the person.
    fn an_older_one_reads(store: &IdentityStore, key: &str) -> (String, bool) {
        let conn = store.conn.lock().unwrap();
        let stmt = conn.prepare("SELECT voice_id, voice_locked <> 0 FROM peer_identities WHERE canonical_key = ?1").unwrap();
        stmt.bind_text(1, key).unwrap();
        assert!(stmt.step().unwrap(), "nobody is {key}");
        (stmt.col_text(0), stmt.col_i64(1) != 0)
    }

    #[test]
    fn an_older_xdive_finds_what_was_chosen_here_also_for_one_that_became_another() {
        let store = IdentityStore::open_in_memory().unwrap();
        for key in ["stays", "goes", "sat"] { comes(&store, key, "Emma"); }
        store.resolve_or_assign(ResolveIdentityReq { canonical_key: "seat:x:1".into(), aliases: vec!["client:1".into()], ..Default::default() }).unwrap();
        for (key, voice) in [("goes", "x-af_ada"), ("seat:x:1", "x-bf_dora")] { store.choose_voice(key, "one", voice, true).unwrap(); }
        store.choose_voice("goes", "two", "en-us-f", false).unwrap();
        assert_eq!(an_older_one_reads(&store, "goes").0, "x-af_ada", "the other engine doesn't speak now");
        assert_eq!(store.register_alias("stays", "goes", "same_chat").unwrap(), "stays");
        store.identity_of_chat(&["sat".to_string()], Some("seat:x:1"), ResolveIdentityReq::default()).unwrap();
        assert_eq!(["stays", "sat"].map(|key| an_older_one_reads(&store, key)), ["x-af_ada", "x-bf_dora"].map(|id| (id.to_string(), true)));
        store.conn.lock().unwrap().exec_batch(
            "INSERT INTO peer_identities (canonical_key, call_name, name_source, voice_id, voice_locked, avatar_seed, created_at_ms, last_seen_at_ms) \
             VALUES ('first', 'Max', 'human_pool', 'x-am_ed', 1, '', 1, 1), ('second', 'Sam', 'human_pool', 'x-am_finn', 1, '', 1, 1)",
        ).unwrap();
        assert_eq!(store.register_alias("first", "second", "same_chat").unwrap(), "first");
        assert_eq!([voice(&store, "one", &offers(&MANY), "first"), an_older_one_reads(&store, "first").0], ["x-am_ed"; 2], "nobody knows which was chosen later, and both say the same");
    }

    /// People go back to an older xdive and forward again, with the same file.
    #[test]
    fn every_voice_is_there_whichever_xdive_was_started_in_between() {
        let dir = temp_dir("old-and-new");
        let (many, few) = (offers(&MANY), offers(&FEW));
        let open = || IdentityStore::open(&dir).unwrap();
        // The statements of an older one, word for word. The values are put in as SQL, so a column's own name leaves it as it is.
        let with = |sql: &str, values: &[&str]| values.iter().enumerate().rev().fold(format!("{sql};"), |sql, (at, value)| sql.replace(&format!("?{}", at + 1), value));
        let older = |work: &str| {
            let conn = SqliteConn::open(Some(&dir.join(DEFAULT_IDENTITIES_DB_FILENAME))).unwrap();
            conn.exec_batch(&format!("PRAGMA foreign_keys = ON; BEGIN IMMEDIATE; PRAGMA defer_foreign_keys = ON; {work} COMMIT;")).unwrap();
        };
        let gives = |key: &str, voice: &str| older(&with(
            "UPDATE peer_identities \
             SET call_name = ?1, name_source = ?2, name_locked = ?3, sex = ?4, \
                 voice_id = ?5, provider = ?6, last_session_title = ?7, last_seen_at_ms = ?8 \
             WHERE canonical_key = ?9",
            &["call_name", "name_source", "name_locked", "sex", voice, "provider", "last_session_title", "2", key],
        ));
        let chooses = |key: &str, voice: &str| older(&with(
            "UPDATE peer_identities \
             SET call_name = ?1, name_source = ?2, name_locked = ?3, sex = ?4, \
                 voice_id = ?5, voice_locked = ?6, pinned = ?7, provider = ?8, \
                 last_seen_at_ms = ?9 \
             WHERE canonical_key = ?10",
            &["call_name", "name_source", "name_locked", "sex", voice, "1", "pinned", "provider", "2", key],
        ));
        let follows = |was: &str, is: &str| with("UPDATE peer_identity_aliases SET canonical_key = ?1 WHERE canonical_key = ?2", &[is, was]);
        let carries_over = |is: &str, voice: &str| with(
            "UPDATE peer_identities SET call_name = ?1, name_source = ?2, name_locked = ?3, sex = ?4, voice_id = ?5, voice_locked = ?6, \
             pinned = ?7, last_session_title = ?8, last_seen_at_ms = ?9 WHERE canonical_key = ?10",
            &["call_name", "name_source", "name_locked", "sex", voice, "1", "pinned", "last_session_title", "last_seen_at_ms", is],
        );
        let said = |store: &IdentityStore, key: &str| [("one", &many), ("two", &few)].map(|(engine, offered)| {
            store.voice_to_speak(engine, offered, None, key).unwrap().map(|voice| (voice.id, voice.by_person)).unwrap()
        });
        let chosen = |id: &str| (id.to_string(), true);
        let store = open();
        for key in ["given", "given-anew", "changed", "winner", "loser", "known"] { comes(&store, key, "Emma"); }
        for seat in ["seat:x:1", "seat:x:2"] {
            store.resolve_or_assign(ResolveIdentityReq { canonical_key: seat.into(), aliases: vec![format!("client:{seat}")], explicit_name: Some("Emma".into()), ..Default::default() }).unwrap();
        }
        drop(store);
        // The first time: nothing of this xdive is in the file yet.
        older("DROP TABLE peer_voices; DROP TRIGGER an_older_xdive_changed_a_voice; DROP TRIGGER an_older_xdive_met_somebody; DROP TRIGGER voices_follow_the_key; DROP TRIGGER voices_leave_the_seat;");
        gives("'given'", "'x-af_bea'");
        chooses("'changed'", "'x-am_finn'");
        chooses("'seat:x:1'", "'en-us-f2'");

        let store = open();
        assert_eq!([said(&store, "given")[0].clone(), said(&store, "changed")[0].clone()], [("x-af_bea".to_string(), false), chosen("x-am_finn")]);
        store.choose_voice("changed", "two", "en-us-m", true).unwrap();
        assert_eq!(said(&store, "changed"), [chosen("x-am_finn"), chosen("en-us-m")], "one choice doesn't take the other's place");
        let own = ["given", "given-anew", "winner", "known"].map(|key| said(&store, key));
        for (key, voices) in [("loser", ["x-bm_gus", "en-us-f"]), ("seat:x:2", ["x-af_ada", "en-us-m"])] {
            store.choose_voice(key, "two", voices[1], false).unwrap();
            store.choose_voice(key, "one", voices[0], true).unwrap();
        }
        store.choose_voice("seat:x:1", "one", "x-am_ed", true).unwrap();
        assert_eq!(["loser", "changed"].map(|key| an_older_one_reads(&store, key)), [chosen("x-bm_gus"), chosen("en-us-m")]);
        drop(store);

        let another = MANY[..4].iter().find(|voice| **voice != own[1][0].0).unwrap();
        gives("'given'", "'x-af_cleo'");
        gives("'given-anew'", &format!("'{another}'"));
        chooses("'changed'", "'x-am_ed'");
        older(&with(
            "INSERT INTO peer_identities \
             (canonical_key, call_name, name_source, name_locked, sex, voice_id, voice_locked, \
              avatar_seed, provider, last_session_title, ephemeral_role, room_id, pinned, \
              created_at_ms, last_seen_at_ms) \
             VALUES (?1, ?2, ?3, 1, ?4, ?5, ?6, ?7, ?8, NULL, NULL, 'main', ?9, ?10, ?11)",
            &["'met'", "'Emma'", "'user_renamed'", "'female'", "'x-bf_dora'", "1", "'met'", "NULL", "0", "2", "2"],
        ));
        // Two turn out to be one.
        older(&(follows("'loser'", "'winner'") + &carries_over("'winner'", "'x-bm_gus'") + &with("DELETE FROM peer_identities WHERE canonical_key = ?1", &["'loser'"]) + &with(
            "INSERT OR REPLACE INTO peer_identity_aliases \
             (alias_key, canonical_key, alias_kind, created_at_ms) \
             VALUES (?1, ?2, ?3, ?4)",
            &["'loser'", "'winner'", "'same_chat'", "2"],
        )));
        // A chat says who it is and leaves its seat: one that was here before, and a new one.
        older(&(follows("'seat:x:1'", "'known'") + &carries_over("'known'", "'x-am_ed'")
            + &with("DELETE FROM peer_identities WHERE canonical_key = ?2 AND canonical_key <> ?1", &["'known'", "'seat:x:1'"])));
        older(&(follows("'seat:x:2'", "'new'") + &with("UPDATE peer_identities SET canonical_key = ?1 WHERE canonical_key = ?2", &["'new'", "'seat:x:2'"])));

        let store = open();
        let all = |store: &IdentityStore| {
            assert_eq!(said(store, "winner"), [chosen("x-bm_gus"), chosen("en-us-f")]);
            assert_eq!(said(store, "known"), [chosen("x-am_ed"), chosen("en-us-f2")]);
            assert_eq!(said(store, "new"), [chosen("x-af_ada"), chosen("en-us-m")]);
            assert_eq!(said(store, "met")[0], chosen("x-bf_dora"));
            assert_eq!(said(store, "given"), [("x-af_cleo".to_string(), false), own[0][1].clone()], "what an older one gave it last, and its own with the other engine");
            assert_eq!(said(store, "given-anew"), own[1], "it had one here before an older one gave it another");
        };
        all(&store);
        assert_eq!(said(&store, "changed"), [chosen("x-am_ed"), chosen("en-us-m")], "the newest one counts, whoever wrote it down");
        for (key, its) in [("winner", &own[2]), ("known", &own[3])] {
            let its = its.iter().map(|(id, _)| format!("{key} 0 {id}")).collect::<Vec<_>>();
            assert!(its.iter().all(|own| rows(&store).iter().any(|row| row.replace("one ", "").replace("two ", "") == *own)), "{key} still has its own: {:?}", rows(&store));
        }
        // Somebody else on the first seat.
        comes(&store, "seat:x:1", "Emma");
        assert!(said(&store, "seat:x:1").iter().all(|(_, by_person)| !by_person));
        store.choose_voice("changed", "one", "x-bm_gus", true).unwrap();
        drop(store);
        // It writes down everything about somebody again, also what it doesn't change.
        chooses("'changed'", "'x-bm_gus'");
        for _ in 0..2 {
            let store = open();
            all(&store);
            assert_eq!(said(&store, "changed"), [chosen("x-bm_gus"), chosen("en-us-m")]);
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn two_in_one_conversation_differ_and_have_their_own_again_an_hour_later() {
        let store = IdentityStore::open_in_memory().unwrap();
        let (one_voice, many) = (offers(&MANY[..1]), offers(&MANY));
        for key in ["a", "b", "c", "man"] { comes(&store, key, if key == "man" { "Max" } else { "Emma" }); }
        // There was only one voice when each of them came.
        assert_eq!(say(&store, "one", &one_voice, ["b", "a", "c"]), [MANY[0]; 3]);
        let met = say(&store, "one", &many, ["c", "a", "b"]);
        assert_eq!(met[2], MANY[0], "whoever was heard with it first keeps it");
        assert!(met.iter().collect::<HashSet<_>>().len() == 3 && met.iter().all(|id| MANY[..4].contains(&id.as_str())), "{met:?}");
        // Others who come don't change who has which.
        for n in 0..9 {
            comes(&store, &format!("new:{n}"), "Emma");
            voice(&store, "one", &many, &format!("new:{n}"));
        }
        assert_eq!(say(&store, "one", &many, ["c", "a", "b"]), met, "and then they stay");
        assert_eq!(["c", "a", "b"].map(|key| shown(&store, "one", &many, key)), met, "the list says the same");
        // What the person chose never gives way, not even when it comes last.
        store.choose_voice("man", "one", MANY[0], true).unwrap();
        assert_eq!(shown(&store, "one", &many, "b"), MANY[0], "nobody has heard the man yet");
        let now = say(&store, "one", &many, ["man", "b", "a", "c"]);
        assert_eq!((now[0].as_str(), now.iter().collect::<HashSet<_>>().len()), (MANY[0], 4), "{now:?}");
        store.choose_voice("c", "one", MANY[0], true).unwrap();
        assert_eq!(say(&store, "one", &many, ["c", "man"]), [MANY[0]; 2], "the person wants it for both");
        store.an_hour_goes_by();
        assert_eq!(["b", "a"].map(|key| shown(&store, "one", &many, key)), [MANY[0]; 2]);
        assert_eq!(say(&store, "one", &many, ["a", "b"])[0], MANY[0], "now this one is first");
        // The one the fewest have is no good for somebody new when somebody heard has it, nor when it's xdive's own.
        for key in ["gone-1", "gone-2", "gone-3", "new"] { comes(&store, key, "Emma"); }
        for (key, voice) in [("gone-1", FEW[1]), ("gone-2", FEW[1]), ("gone-3", FEW[1])] { store.choose_voice(key, "two", voice, true).unwrap(); }
        store.was_heard("", "two", FEW[0]);
        assert_eq!(say(&store, "two", &offers(&FEW), ["new"]), [FEW[1]]);
    }

    #[test]
    fn an_english_ai_gets_an_english_voice_while_one_is_free() {
        let store = IdentityStore::open_in_memory().unwrap();
        let pokka = offers(&POKKA.split(' ').collect::<Vec<_>>());
        assert_eq!(pokka.len(), 30);
        let come = |n: usize, name: &str| {
            let key = format!("{name}:{n}");
            comes(&store, &key, name);
            let voice = store.voice_to_speak("pokka", &pokka, Some("en"), &key).unwrap().unwrap().id;
            store.was_heard(&key, "pokka", &voice);
            voice
        };
        let (women, men): (Vec<String>, Vec<String>) = ((0..4).map(|n| come(n, "Emma")).collect(), (0..7).map(|n| come(n, "Max")).collect());
        assert!(women.iter().chain(&men).all(|voice| voice.starts_with("en-")), "{women:?} {men:?}");
        assert_eq!(women.iter().chain(&men).collect::<HashSet<_>>().len(), 11, "all of them differ");
        // For the fifth woman of this hour another one stands in. Her own speaks English.
        let fifth = come(40, "Emma");
        assert!(!women.contains(&fifth) && fifth.ends_with("-f"), "{fifth}");
        store.an_hour_goes_by();
        assert!(women.contains(&shown(&store, "pokka", &pokka, "Emma:40")));
        assert!((4..40).all(|n| { store.an_hour_goes_by(); come(n, "Emma").starts_with("en-") }), "alone each speaks English, however many there are");
    }

    #[test]
    fn a_voice_from_before_belongs_to_the_engine_that_offers_it() {
        let dir = temp_dir("before");
        let store = IdentityStore::open(&dir).unwrap();
        for key in ["own", "chosen"] { comes(&store, key, "Emma"); }
        // The way an older xdive wrote it down.
        store.conn.lock().unwrap().exec_batch(
            "UPDATE peer_identities SET voice_id = 'x-af_bea' WHERE canonical_key = 'own'; UPDATE peer_identities SET voice_id = 'x-am_finn', voice_locked = 1 WHERE canonical_key = 'chosen'",
        ).unwrap();
        drop(store);
        let store = IdentityStore::open(&dir).unwrap();
        let (many, few) = (offers(&MANY), offers(&FEW));
        assert_eq!([voice(&store, "two", &few, "chosen"), voice(&store, "two", &[], "own")], ["en-us-m", "x-af_bea"], "without a list it's as before");
        assert!(FEW[..2].contains(&voice(&store, "two", &few, "own").as_str()), "it has a woman's name");
        assert_eq!([voice(&store, "one", &many, "own"), voice(&store, "one", &many, "chosen")], ["x-af_bea", "x-am_finn"]);
        assert!(store.voices_with("one", &many, None, &["chosen".into()]).unwrap()["chosen"].by_person);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_voice_from_before_stays_whatever_it_sounds_like() {
        let dir = temp_dir("misfits");
        let before = [("fits", "en-us-f", 0), ("unknown", "x-af_bea", 0), ("a-man's", "en-us-m", 0), ("japanese", "ja-f", 0), ("chosen", "ja-m", 1)];
        for (key, voice, by_person) in before {
            let store = IdentityStore::open(&dir).unwrap();
            comes(&store, key, "Emma");
            store.conn.lock().unwrap().exec_batch(&format!("UPDATE peer_identities SET voice_id = '{voice}', voice_locked = {by_person} WHERE canonical_key = '{}'", key.replace('\'', "''"))).unwrap();
        }
        let store = IdentityStore::open(&dir).unwrap();
        let offered = offers(&before.map(|(_, voice, _)| voice));
        assert_eq!(before.map(|(key, ..)| store.voice_to_speak("one", &offered, Some("en"), key).unwrap().unwrap().id), before.map(|(_, voice, _)| voice));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_voice_from_before_counts_again_when_it_only_comes_with_a_later_start() {
        let dir = temp_dir("not-moved");
        let store = IdentityStore::open(&dir).unwrap();
        comes(&store, "a", "Emma");
        store.conn.lock().unwrap().exec_batch(
            "DROP TRIGGER an_older_xdive_changed_a_voice; UPDATE peer_identities SET voice_id = 'x-af_bea'; \
             CREATE TRIGGER full BEFORE INSERT ON peer_voices BEGIN SELECT RAISE(ABORT, 'the disk is full'); END",
        ).unwrap();
        drop(store);
        let store = IdentityStore::open(&dir).unwrap();
        assert_eq!(store.get_identity("a").unwrap().call_name, "Emma");
        store.conn.lock().unwrap().exec_batch("DROP TRIGGER full").unwrap();
        let many = offers(&MANY);
        let meanwhile = voice(&store, "one", &many[2..], "a");
        assert_eq!((meanwhile != "x-af_bea", voice(&store, "one", &many, "a")), (true, meanwhile));
        drop(store);
        assert_eq!(voice(&IdentityStore::open(&dir).unwrap(), "one", &many, "a"), "x-af_bea", "it's the older one");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_choice_that_was_not_heard_is_news_until_the_person_knows() {
        let dir = temp_dir("voice-news");
        let store = IdentityStore::open(&dir).unwrap();
        comes(&store, "a", "Comet");
        assert_eq!(store.was_heard("a", "one", "x-af_ada"), None, "nobody chose");
        store.choose_voice("a", "one", "af_bea", true).unwrap();
        assert_eq!(store.was_heard("a", "one", "x-af_bea"), None, "that is the same one");
        assert_eq!(store.was_heard("a", "two", "en-us-f"), None, "it was chosen for another engine");
        let loss = VoiceSubstitution { voice: "af_bea".into(), active: true };
        for _ in 0..2 { assert_eq!(store.was_heard("a", "one", "x-af_ada").as_ref(), Some(&loss), "no app was there"); }
        assert!(store.was_told("a", "one", &loss));
        drop(store);
        let store = IdentityStore::open(&dir).unwrap();
        assert_eq!(store.was_heard("a", "one", ""), None);
        assert!(!store.choose_voice("a", "one", "af_bea", true).unwrap());
        assert_eq!(store.was_heard("a", "one", ""), None);
        assert!(store.choose_voice("a", "one", "x-af_cleo", true).unwrap());
        assert_eq!(store.was_heard("a", "one", "").unwrap().voice, "x-af_cleo", "another choice, and an unknown voice");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn joining_a_split_thread_can_stop_and_begin_again() {
        let store = IdentityStore::open_in_memory().unwrap();
        let (thread, session) = ("t3:mcp:launch:one", "session:mcp:launch:one");
        for key in [session, thread] {
            store.resolve_or_assign(ResolveIdentityReq { canonical_key: key.into(), ..Default::default() }).unwrap();
        }
        store.began(session, 1);
        store.register_alias(session, "client:early", "same_chat").unwrap();
        store.rename_identity(session, None, Some(true), None, true).unwrap();
        store.choose_voice(session, "one", "chosen", true).unwrap();
        store.set_character(session, "animals/owl", true).unwrap();
        store.set_character(thread, "animals/fox", false).unwrap();
        store.rename_identity(thread, Some("Compass"), None, None, true).unwrap();

        // Interrupt after the old row is gone, just before its key is kept.
        let sql = |sql| store.conn.lock().unwrap().exec_batch(sql).unwrap();
        sql("CREATE TEMP TRIGGER stop BEFORE INSERT ON peer_identity_aliases BEGIN SELECT RAISE(ABORT, 'stop'); END");
        assert!(store.join_split_threads().is_err());
        assert_eq!(store.resolve_alias("client:early").as_deref(), Some(session));
        assert!(!store.get_identity(thread).unwrap().pinned);
        sql("DROP TRIGGER stop");
        store.join_split_threads().unwrap();
        let stamp = store.alias_stamp();
        store.join_split_threads().unwrap();
        assert_eq!(store.alias_stamp(), stamp);
        assert_eq!(store.conn.lock().unwrap().query_i64("SELECT count(*) FROM peer_identities").unwrap(), 1);
        for key in [thread, session, "client:early"] {
            let who = store.get_identity(key).unwrap();
            assert_eq!((who.canonical_key.as_str(), who.call_name.as_str(), who.name_locked, who.pinned), (thread, "Compass", true, true));
            assert_eq!(store.character_of(key).as_deref(), Some("animals/owl"));
            let voice = store.voice_to_speak("one", &[], None, key).unwrap().unwrap();
            assert!(voice.by_person && voice.id == "chosen");
        }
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
                ..Default::default()
            })
            .unwrap();
        assert_eq!(id2.canonical_key, id1.canonical_key);
        assert_eq!(id2.call_name, "Robbie");
        assert_eq!(id2.avatar_seed, id1.avatar_seed);
        assert_eq!(id2.last_session_title.as_deref(), Some("neon lead for lots of stuff"));
    }

    #[test]
    fn rename_locks_identity_and_survives_three_restarts_preserving_seed() {
        let dir = temp_dir("restart");
        let key = "agy:cbdb54c2-1111-2222-3333-444444444444";
        let initial = {
            let store = IdentityStore::open(&dir).unwrap();
            let assigned = store
                .resolve_or_assign(ResolveIdentityReq {
                    canonical_key: key.into(),
                    provider: Some("antigravity".into()),
                    favorites: vec![FavoriteName { name: "Emma".into(), sex: Some("female".into()) }],
                    ..Default::default()
                })
                .unwrap();
            let renamed = store
                .rename_identity(key, Some("Elena"), Some(true), None, true)
                .unwrap();
            assert_eq!(renamed.call_name, "Elena");
            assert!(renamed.name_locked);
            assert_eq!(renamed.name_source, "user_renamed");
            assert_eq!(renamed.avatar_seed, assigned.avatar_seed);
            renamed
        };

        for _ in 0..3 {
            let reopened = IdentityStore::open(&dir).unwrap();
            let got = reopened
                .resolve_or_assign(ResolveIdentityReq {
                    canonical_key: key.into(),
                    explicit_name: Some("AttemptedOverwrite".into()),
                    ..Default::default()
                })
                .unwrap();
            assert_eq!(got.call_name, "Elena");
            assert!(got.name_locked);
            assert_eq!(got.avatar_seed, initial.avatar_seed);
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
                live_keys: live.clone(),
                ..Default::default()
            })
            .unwrap();
        // Unblocked favorite "Emma" reclaimed from stale legacy seat
        assert_eq!(assigned.call_name, "Emma");
        // Sex-first voice parity: MUST get a female voice, never kokoro-am_liam!
        let offered = offers(&["record:voice:kokoro-af_alloy", "record:voice:kokoro-af_bella", "record:voice:kokoro-am_liam"]);
        let its = store.voices_with("one", &offered, None, &[assigned.canonical_key.clone()]).unwrap()[&assigned.canonical_key].id.clone();
        assert!(its.contains("af_"), "female name Emma must get female voice, got {its}");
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
        let long_ago = now_unix_ms() - 40 * 86_400_000;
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
