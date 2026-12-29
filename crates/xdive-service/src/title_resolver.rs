//! `< 1ms` cached read-only session title & cross-harness alias resolver.
//!
//! Driven by `title_sources` in `agent-harnesses.json` (zero hardcoded vendor switches).
//! Uses `SQLITE_OPEN_READONLY` + `busy_timeout=50ms` so it never creates files or blocks
//! T3 Code, Antigravity, or Codex writers.

use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString};
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::os::raw::{c_char, c_int};
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::{Arc, Mutex, TryLockError};
use std::thread;
use std::time::{Duration, Instant};

const SQLITE_OK: c_int = 0;
const SQLITE_ROW: c_int = 100;
const SQLITE_DONE: c_int = 101;
const SQLITE_OPEN_READONLY: c_int = 0x0000_0001;
const SQLITE_OPEN_URI: c_int = 0x0000_0040;
const SQLITE_OPEN_NOMUTEX: c_int = 0x0000_8000;

#[repr(C)]
struct Sqlite3 {
    _private: [u8; 0],
}

#[repr(C)]
struct Sqlite3Stmt {
    _private: [u8; 0],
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
    fn sqlite3_prepare_v2(
        db: *mut Sqlite3,
        z_sql: *const c_char,
        n_byte: c_int,
        pp_stmt: *mut *mut Sqlite3Stmt,
        pz_tail: *mut *const c_char,
    ) -> c_int;
    fn sqlite3_finalize(stmt: *mut Sqlite3Stmt) -> c_int;
    fn sqlite3_step(stmt: *mut Sqlite3Stmt) -> c_int;
    fn sqlite3_column_count(stmt: *mut Sqlite3Stmt) -> c_int;
    fn sqlite3_column_name(stmt: *mut Sqlite3Stmt, col: c_int) -> *const c_char;
    fn sqlite3_column_text(stmt: *mut Sqlite3Stmt, col: c_int) -> *const u8;
    fn sqlite3_column_bytes(stmt: *mut Sqlite3Stmt, col: c_int) -> c_int;
    fn sqlite3_column_int64(stmt: *mut Sqlite3Stmt, col: c_int) -> i64;
}

struct RoSqlite {
    raw: *mut Sqlite3,
}

impl Drop for RoSqlite {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe {
                let _ = sqlite3_close(self.raw);
            }
            self.raw = ptr::null_mut();
        }
    }
}

impl RoSqlite {
    /// A write-ahead database whose app closed cleanly has no `-wal` file, and a read-only open
    /// cannot create one, so every query failed. Nothing is writing it then: read it as it stands.
    fn read_only_uri(path: &Path) -> String {
        let mut uri = String::from("file:");
        for byte in path.to_string_lossy().bytes() {
            match byte {
                b'/' | b'-' | b'_' | b'.' | b'~' => uri.push(byte as char),
                b if b.is_ascii_alphanumeric() => uri.push(b as char),
                b => uri.push_str(&format!("%{b:02X}")),
            }
        }
        let mut wal = path.as_os_str().to_owned();
        wal.push("-wal");
        if !Path::new(&wal).exists() {
            uri.push_str("?immutable=1");
        }
        uri
    }

    fn open_ro(path: &Path) -> Option<Self> {
        if !path.is_file() {
            return None;
        }
        let c_path = CString::new(Self::read_only_uri(path)).ok()?;
        let mut raw: *mut Sqlite3 = ptr::null_mut();
        let rc = unsafe {
            sqlite3_open_v2(
                c_path.as_ptr(),
                &mut raw,
                SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_URI,
                ptr::null(),
            )
        };
        if rc != SQLITE_OK || raw.is_null() {
            if !raw.is_null() {
                unsafe {
                    let _ = sqlite3_close(raw);
                }
            }
            return None;
        }
        unsafe {
            let _ = sqlite3_busy_timeout(raw, 50);
        }
        Some(Self { raw })
    }

    fn query_rows(&self, sql: &str) -> Vec<HashMap<String, String>> {
        let mut stmt: *mut Sqlite3Stmt = ptr::null_mut();
        let bytes = sql.as_bytes();
        let rc = unsafe {
            sqlite3_prepare_v2(
                self.raw,
                bytes.as_ptr() as *const c_char,
                bytes.len() as c_int,
                &mut stmt,
                ptr::null_mut(),
            )
        };
        if rc != SQLITE_OK || stmt.is_null() {
            return Vec::new();
        }
        let col_count = unsafe { sqlite3_column_count(stmt) }.max(0);
        let col_names: Vec<String> = (0..col_count)
            .map(|c| {
                let p = unsafe { sqlite3_column_name(stmt, c) };
                if p.is_null() {
                    format!("col_{c}")
                } else {
                    unsafe { CStr::from_ptr(p).to_string_lossy().into_owned() }
                }
            })
            .collect();

        let mut rows = Vec::new();
        loop {
            let step_rc = unsafe { sqlite3_step(stmt) };
            if step_rc == SQLITE_ROW {
                let mut row = HashMap::with_capacity(col_count as usize);
                for (c, name) in col_names.iter().enumerate() {
                    let ptr = unsafe { sqlite3_column_text(stmt, c as c_int) };
                    let val = if ptr.is_null() {
                        String::new()
                    } else {
                        let len = unsafe { sqlite3_column_bytes(stmt, c as c_int) }.max(0) as usize;
                        let sl = unsafe { std::slice::from_raw_parts(ptr, len) };
                        String::from_utf8_lossy(sl).into_owned()
                    };
                    if val.is_empty() {
                        let n = unsafe { sqlite3_column_int64(stmt, c as c_int) };
                        if n != 0 {
                            row.insert(name.clone(), n.to_string());
                            continue;
                        }
                    }
                    row.insert(name.clone(), val);
                }
                rows.push(row);
            } else if step_rc == SQLITE_DONE {
                break;
            } else {
                break;
            }
        }
        unsafe {
            let _ = sqlite3_finalize(stmt);
        }
        rows
    }
}

#[derive(Debug, Clone)]
pub struct ResolvedTitle {
    pub title: String,
    pub source_id: String,
    pub priority: i32,
}

/// How often xdive looks who is here and what their chats are called while no connection comes or goes.
pub const SLOW_BEAT: Duration = Duration::from_secs(15);

/// Whether a look that holds this is still under way. On a very busy computer one takes longer than the time to the next: then nobody
/// begins another beside it, and the first who asks after it does.
pub fn is_under_way<T>(look: &Mutex<T>) -> bool {
    matches!(look.try_lock(), Err(TryLockError::WouldBlock))
}

/// A connection came or went: look again soon, and once for all that come together.
pub fn look_soon(good_until: &mut Option<Instant>) {
    let soon = Instant::now() + Duration::from_secs(2);
    *good_until = good_until.map(|until| until.min(soon));
}

#[derive(Debug, Default)]
struct TitleCacheState {
    good_until: Option<Instant>,
    titles_by_key: HashMap<String, ResolvedTitle>,
    /// The host's own id and the id of a run, both in full.
    threads: Vec<(String, Option<String>)>,
    /// Which chat was started by which other one.
    started_in: HashMap<String, String>,
    model_providers: HashMap<String, String>,
    /// Whether the AI of a chat is working, by the chat's bare id. Only of sources that say which statuses mean that (`at_work`).
    at_work: HashMap<String, bool>,
    not_fully_idle_ids: HashSet<String>,
    active_lock_ids: HashSet<String>,
}

/// A name without the app in front of it, in small letters.
fn bare(name: &str) -> String {
    name.rsplit(':').next().unwrap_or(name).to_ascii_lowercase()
}

/// The id a program uses for a run, without the wrapper its host writes.
fn native_id(id: &str) -> &str {
    id.strip_prefix("native-thread:").or_else(|| id.strip_prefix("agy:")).unwrap_or(id)
}

impl TitleCacheState {
    /// The bare ids of a chat: its own, and those of the sessions that run in it when it is a thread.
    fn ids_of<'a>(&'a self, name: &'a str) -> impl Iterator<Item = String> + 'a {
        let inner = self.threads.iter().filter(move |(thread, _)| Some(thread.as_str()) == name.strip_prefix("t3:")).filter_map(|(_, native)| native.as_deref());
        std::iter::once(name).chain(inner).map(bare)
    }
}

pub struct TitleResolver {
    home_dir: PathBuf,
    cache: Mutex<TitleCacheState>,
    /// What each file of a chat said, and when it was written then. Only a file that changed is read again. Held by whoever looks.
    tails: Mutex<HashMap<PathBuf, (std::time::SystemTime, Option<String>)>>,
    sources_override: Option<Vec<Value>>,
}

fn sanitize_title(raw: &str, max_chars: Option<usize>) -> Option<String> {
    let normalized = raw.replace("\\n", "\n");
    let first_line = normalized
        .lines()
        .map(|l| l.trim())
        .find(|l| !l.is_empty())?
        .trim_start_matches('#')
        .trim();
    let collapsed = first_line.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        return None;
    }
    let cap = max_chars.unwrap_or(96);
    if collapsed.chars().count() > cap {
        let clipped: String = collapsed.chars().take(cap.saturating_sub(1)).collect();
        Some(format!("{}…", clipped.trim_end()))
    } else {
        Some(collapsed)
    }
}

fn expand_home(tmpl: &str, home: &Path) -> String {
    tmpl.replace("{home}", &home.to_string_lossy())
}

/// Simple 1-level or 2-level `*` glob expander (zero external crate dependency).
fn expand_simple_glob(pattern: &str) -> Vec<PathBuf> {
    if !pattern.contains('*') {
        let p = PathBuf::from(pattern);
        return if p.exists() { vec![p] } else { Vec::new() };
    }
    let parts: Vec<&str> = pattern.split('/').collect();
    let mut current: Vec<PathBuf> = if pattern.starts_with('/') {
        vec![PathBuf::from("/")]
    } else {
        vec![PathBuf::from(".")]
    };
    for part in parts {
        if part.is_empty() {
            continue;
        }
        let mut next = Vec::new();
        if part.contains('*') {
            let (prefix, suffix) = part.split_once('*').unwrap_or(("", ""));
            for dir in &current {
                let Ok(rd) = fs::read_dir(dir) else {
                    continue;
                };
                for ent in rd.flatten() {
                    let name = ent.file_name().to_string_lossy().into_owned();
                    if name.starts_with(prefix) && name.ends_with(suffix) {
                        next.push(ent.path());
                    }
                }
            }
        } else {
            for dir in &current {
                let cand = dir.join(part);
                if cand.exists() {
                    next.push(cand);
                }
            }
        }
        current = next;
        if current.is_empty() {
            break;
        }
    }
    current
}

fn read_jsonl_tail_title(path: &Path, tail_bytes: usize, fields: &[(String, String)]) -> Option<String> {
    let mut fh = File::open(path).ok()?;
    let len = fh.metadata().ok()?.len() as usize;
    let start = len.saturating_sub(tail_bytes);
    if start > 0 {
        fh.seek(SeekFrom::Start(start as u64)).ok()?;
    }
    let mut buf = Vec::with_capacity(len - start);
    fh.read_to_end(&mut buf).ok()?;
    let text = String::from_utf8_lossy(&buf);
    let mut best_rank: Option<(usize, String)> = None;
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || !trimmed.starts_with('{') {
            continue;
        }
        let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        let row_type = obj.get("type").and_then(|v| v.as_str()).unwrap_or("");
        for (rank, (want_type, key)) in fields.iter().enumerate() {
            if row_type == want_type {
                if let Some(raw_title) = obj.get(key).and_then(|v| v.as_str()) {
                    if let Some(clean) = sanitize_title(raw_title, Some(96)) {
                        // Prefer lower rank (custom-title < ai-title < summary), and later line on tie
                        if best_rank.as_ref().map(|(r, _)| rank <= *r).unwrap_or(true) {
                            best_rank = Some((rank, clean));
                        }
                    }
                }
            }
        }
    }
    best_rank.map(|(_, t)| t)
}

fn embedded_title_sources() -> Vec<Value> {
    let raw = include_str!("../../../tools/route-model-calls/read-data/agent-harnesses.json");
    serde_json::from_str::<Value>(raw)
        .ok()
        .and_then(|v| v.get("title_sources").and_then(|a| a.as_array()).cloned())
        .unwrap_or_default()
}

fn insert_if_higher_priority(
    map: &mut HashMap<String, ResolvedTitle>,
    key: String,
    title: &str,
    source_id: &str,
    priority: i32,
) {
    let k = key.trim().to_ascii_lowercase();
    if k.is_empty() {
        return;
    }
    let replace = map
        .get(&k)
        .map(|cur| priority >= cur.priority)
        .unwrap_or(true);
    if replace {
        map.insert(
            k,
            ResolvedTitle {
                title: title.to_string(),
                source_id: source_id.to_string(),
                priority,
            },
        );
    }
}

impl TitleResolver {
    pub fn new(home_dir: PathBuf) -> Self {
        Self {
            home_dir,
            cache: Mutex::new(TitleCacheState::default()),
            tails: Mutex::default(),
            sources_override: None,
        }
    }

    pub fn with_sources(home_dir: PathBuf, sources: Vec<Value>) -> Self {
        Self {
            home_dir,
            cache: Mutex::new(TitleCacheState::default()),
            tails: Mutex::default(),
            sources_override: Some(sources),
        }
    }

    pub fn look_soon(&self) {
        if let Ok(mut guard) = self.cache.lock() {
            look_soon(&mut guard.good_until);
        }
    }

    /// Looks again when it's time, on a thread of its own: whoever asks gets what is known. Only the very first look is waited for.
    pub fn refresh_if_stale(self: &Arc<Self>) {
        {
            let Ok(mut known) = self.cache.lock() else { return };
            let now = Instant::now();
            match known.good_until {
                Some(until) if now < until || is_under_way(&self.tails) => return,
                // Said before the look, so that a connection that comes meanwhile can still ask for the next one soon.
                Some(_) => known.good_until = Some(now + SLOW_BEAT),
                None => {
                    drop(known);
                    return self.look(true);
                }
            }
        }
        let titles = Arc::clone(self);
        let _ = thread::Builder::new().name("xdive-titles".into()).spawn(move || titles.look(false));
    }

    fn look(&self, is_first: bool) {
        let Ok(mut tails) = self.tails.lock() else {
            return;
        };
        if is_first && self.cache.lock().is_ok_and(|known| known.good_until.is_some()) {
            return; // somebody else looked while this one waited
        }
        let mut before = std::mem::take(&mut *tails);
        let sources = self
            .sources_override
            .clone()
            .unwrap_or_else(embedded_title_sources);

        let mut titles_by_key: HashMap<String, ResolvedTitle> = HashMap::new();
        let mut threads = Vec::new();
        let mut started_in: HashMap<String, String> = HashMap::new();
        let mut model_providers: HashMap<String, String> = HashMap::new();
        let mut at_work: HashMap<String, bool> = HashMap::new();
        let mut not_fully_idle_ids: HashSet<String> = HashSet::new();
        let mut active_lock_ids: HashSet<String> = HashSet::new();

        for src in &sources {
            let source_id = src.get("id").and_then(|v| v.as_str()).unwrap_or("unknown");
            let kind = src.get("kind").and_then(|v| v.as_str()).unwrap_or("");
            let priority = src.get("priority").and_then(|v| v.as_i64()).unwrap_or(50) as i32;
            let max_chars = src
                .get("sanitize_first_line_max_chars")
                .and_then(|v| v.as_u64())
                .map(|n| n as usize);

            if kind == "sqlite_ro" {
                let query = src.get("query").and_then(|v| v.as_str()).unwrap_or("");
                if query.is_empty() {
                    continue;
                }
                let mut db_paths: Vec<PathBuf> = Vec::new();
                if let Some(p) = src.get("db_path").and_then(|v| v.as_str()) {
                    let expanded = PathBuf::from(expand_home(p, &self.home_dir));
                    if expanded.is_file() {
                        db_paths.push(expanded);
                    }
                }
                if let Some(g) = src.get("db_glob").and_then(|v| v.as_str()) {
                    db_paths.extend(expand_simple_glob(&expand_home(g, &self.home_dir)));
                }
                if db_paths.is_empty() {
                    if let Some(fg) = src.get("fallback_glob").and_then(|v| v.as_str()) {
                        db_paths.extend(expand_simple_glob(&expand_home(fg, &self.home_dir)));
                    }
                }
                if let Some(locks_dir) = src.get("locks_dir").and_then(|v| v.as_str()) {
                    let ldir = PathBuf::from(expand_home(locks_dir, &self.home_dir));
                    if let Ok(rd) = fs::read_dir(&ldir) {
                        for ent in rd.flatten() {
                            if let Some(stem) = ent.path().file_stem().and_then(|s| s.to_str()) {
                                active_lock_ids.insert(stem.to_ascii_lowercase());
                            }
                        }
                    }
                }

                for dbp in db_paths {
                    let Some(db) = RoSqlite::open_ro(&dbp) else {
                        continue;
                    };
                    for row in db.query_rows(query) {
                        let raw_title = row.get("title").map(|s| s.as_str()).unwrap_or("");
                        let clean_title = sanitize_title(raw_title, max_chars);

                        // T3 provider_threads join: extract T3 thread_id + provider_thread_id (e.g. native-thread:<uuid>)
                        let thread_id = row.get("thread_id").map(|s| s.trim()).filter(|s| !s.is_empty());
                        let provider_tid = row
                            .get("provider_thread_id")
                            .map(|s| s.trim())
                            .filter(|s| !s.is_empty());
                        let conv_id = row
                            .get("conversation_id")
                            .map(|s| s.trim())
                            .filter(|s| !s.is_empty());
                        let generic_id = row.get("id").map(|s| s.trim()).filter(|s| !s.is_empty());

                        if row.get("not_fully_idle").map(|s| s.as_str()) == Some("1") {
                            if let Some(cid) = conv_id {
                                not_fully_idle_ids.insert(cid.to_ascii_lowercase());
                                not_fully_idle_ids.insert(format!("agy:{}", cid.to_ascii_lowercase()));
                            }
                        }

                        let status = row.get("status").filter(|s| !s.is_empty());
                        let chat = provider_tid.or(conv_id).or(generic_id);
                        if let (Some(working), Some(status), Some(id)) = (src["at_work"].as_array(), status, chat) {
                            at_work.insert(bare(id), working.iter().any(|one| one == status.as_str()));
                        }

                        let own_key = thread_id.map(|id| ("t3", id)).or(conv_id.map(|id| ("agy", id)));
                        if let (Some((app, id)), Some(parent)) = (own_key, row.get("parent_id").map(|s| s.trim()).filter(|s| !s.is_empty())) {
                            started_in.insert(format!("{app}:{id}"), format!("{app}:{parent}"));
                        }

                        if let Some(tid) = thread_id {
                            let native = provider_tid.map(native_id).filter(|id| !id.is_empty());
                            threads.push((tid.to_string(), native.map(String::from)));
                            if let Some(ref ct) = clean_title {
                                insert_if_higher_priority(&mut titles_by_key, tid.to_string(), ct, source_id, priority);
                                insert_if_higher_priority(&mut titles_by_key, format!("t3:{tid}"), ct, source_id, priority);
                                if let Some(id) = native {
                                    for key in [id.to_string(), format!("agy:{id}"), format!("session:{id}")] {
                                        insert_if_higher_priority(&mut titles_by_key, key, ct, source_id, priority);
                                    }
                                }
                            }
                        } else if let Some(cid) = conv_id {
                            if let Some(ref ct) = clean_title {
                                insert_if_higher_priority(&mut titles_by_key, cid.to_string(), ct, source_id, priority);
                                insert_if_higher_priority(&mut titles_by_key, format!("agy:{cid}"), ct, source_id, priority);
                                insert_if_higher_priority(&mut titles_by_key, format!("session:{cid}"), ct, source_id, priority);
                            }
                        } else if let Some(gid) = generic_id {
                            if let Some(served) = row.get("model_provider") {
                                model_providers.insert(gid.to_ascii_lowercase(), served.clone());
                            }
                            if let Some(ref ct) = clean_title {
                                insert_if_higher_priority(&mut titles_by_key, gid.to_string(), ct, source_id, priority);
                                insert_if_higher_priority(&mut titles_by_key, format!("codex:{gid}"), ct, source_id, priority);
                                insert_if_higher_priority(&mut titles_by_key, format!("session:{gid}"), ct, source_id, priority);
                            }
                        }
                    }
                }
            } else if kind == "jsonl_tail" {
                let Some(glob_pat) = src.get("glob").and_then(|v| v.as_str()) else {
                    continue;
                };
                let tail_bytes = src
                    .get("tail_bytes")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(65536) as usize;
                let fields: Vec<(String, String)> = src
                    .get("title_fields_in_order")
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|item| {
                                let t = item.get("type")?.as_str()?.to_string();
                                let k = item.get("key")?.as_str()?.to_string();
                                Some((t, k))
                            })
                            .collect()
                    })
                    .unwrap_or_else(|| {
                        vec![
                            ("custom-title".into(), "customTitle".into()),
                            ("ai-title".into(), "aiTitle".into()),
                            ("summary".into(), "summary".into()),
                        ]
                    });
                // Bound disk work: sort matched JSONLs by mtime desc and inspect newest 64
                let mut candidates: Vec<(std::time::SystemTime, PathBuf)> =
                    expand_simple_glob(&expand_home(glob_pat, &self.home_dir))
                        .into_iter()
                        .filter_map(|p| {
                            let mt = fs::metadata(&p).ok()?.modified().ok()?;
                            Some((mt, p))
                        })
                        .collect();
                candidates.sort_by(|a, b| b.0.cmp(&a.0));
                candidates.truncate(64);
                for (written, path) in candidates {
                    let known = before.remove(&path).filter(|(at, _)| *at == written).map(|(_, title)| title);
                    let title = known.unwrap_or_else(|| read_jsonl_tail_title(&path, tail_bytes, &fields));
                    tails.insert(path.clone(), (written, title.clone()));
                    let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
                        continue;
                    };
                    if let Some(clean) = title {
                        insert_if_higher_priority(&mut titles_by_key, stem.to_string(), &clean, source_id, priority);
                        insert_if_higher_priority(&mut titles_by_key, format!("claude:{stem}"), &clean, source_id, priority);
                        insert_if_higher_priority(&mut titles_by_key, format!("session:{stem}"), &clean, source_id, priority);
                    }
                }
            }
        }

        let Ok(mut guard) = self.cache.lock() else {
            return;
        };
        guard.titles_by_key = titles_by_key;
        guard.threads = threads;
        guard.started_in = started_in;
        guard.model_providers = model_providers;
        guard.at_work = at_work;
        guard.not_fully_idle_ids = not_fully_idle_ids;
        guard.active_lock_ids = active_lock_ids;
        guard.good_until.get_or_insert(Instant::now() + SLOW_BEAT);
    }

    pub fn lookup_title(
        self: &Arc<Self>,
        session_id: Option<&str>,
        actor_id: Option<&str>,
        where_map: Option<&HashMap<String, String>>,
    ) -> Option<ResolvedTitle> {
        self.refresh_if_stale();
        let guard = self.cache.lock().ok()?;
        let mut keys: Vec<String> = Vec::new();
        if let Some(sid) = session_id.map(|s| s.trim()).filter(|s| !s.is_empty()) {
            keys.push(sid.to_ascii_lowercase());
            keys.push(format!("agy:{}", sid.to_ascii_lowercase()));
            keys.push(format!("t3:{}", sid.to_ascii_lowercase()));
            keys.push(format!("claude:{}", sid.to_ascii_lowercase()));
            keys.push(format!("codex:{}", sid.to_ascii_lowercase()));
        }
        if let Some(aid) = actor_id.map(|s| s.trim()).filter(|s| !s.is_empty()) {
            keys.push(aid.to_ascii_lowercase());
            if let Some((_, rhs)) = aid.split_once(':') {
                keys.push(rhs.to_ascii_lowercase());
            }
        }
        if let Some(wm) = where_map {
            for v in wm.values() {
                let clean = v.trim().to_ascii_lowercase();
                if !clean.is_empty() {
                    keys.push(clean);
                }
            }
        }
        let mut best: Option<ResolvedTitle> = None;
        for k in keys {
            if let Some(hit) = guard.titles_by_key.get(&k) {
                if best.as_ref().map(|b| hit.priority > b.priority).unwrap_or(true) {
                    best = Some(hit.clone());
                }
            }
        }
        best
    }

    /// A thread or one of its runs, as the host wrote it. Colons inside either id belong to it.
    pub fn t3_thread_id_for(self: &Arc<Self>, id_or_session: &str) -> Option<String> {
        self.refresh_if_stale();
        let cache = self.cache.lock().ok()?;
        let name = id_or_session.trim();
        let session = name.strip_prefix("session:");
        let thread = name.strip_prefix("t3:").or(session);
        let run = session.unwrap_or(name);
        let own = cache.threads.iter().find(|(id, _)| id == name || Some(id.as_str()) == thread);
        let hosted = || cache.threads.iter().find(|(_, native)| native.as_ref().is_some_and(|id| {
            id.eq_ignore_ascii_case(run) || id.eq_ignore_ascii_case(native_id(run))
        }));
        own.or_else(hosted).map(|(id, _)| id.clone())
    }

    /// The chat that started this one (`t3:<id>`, `agy:<id>`), from the app's own store.
    pub fn started_in(self: &Arc<Self>, key: &str) -> Option<String> {
        self.refresh_if_stale();
        self.cache.lock().ok()?.started_in.get(key).cloned()
    }

    /// Who runs the model of a chat, when its program can be used with several and wrote it down. `name` is one of the chat's
    /// names: `session:<id>`, or `t3:<id>` for the thread it runs in.
    pub fn model_provider_of(self: &Arc<Self>, name: &str) -> Option<String> {
        self.refresh_if_stale();
        let cache = self.cache.lock().ok()?;
        let served = cache.ids_of(name).find_map(|id| cache.model_providers.get(&id).cloned());
        served
    }

    /// Whether the AI of a chat is working right now, by one of the chat's names as in `model_provider_of`. None when no source says.
    pub fn at_work(self: &Arc<Self>, name: &str) -> Option<bool> {
        self.refresh_if_stale();
        let cache = self.cache.lock().ok()?;
        let working = cache.ids_of(name).filter_map(|id| cache.at_work.get(&id).copied()).reduce(|one, other| one || other);
        working
    }

    /// As if a source had just said it.
    #[cfg(test)]
    pub(crate) fn says_at_work(&self, id: &str, yes: bool) {
        let mut cache = self.cache.lock().unwrap();
        cache.good_until = Some(Instant::now() + Duration::from_secs(3600));
        cache.at_work.insert(bare(id), yes);
    }

    pub fn is_open_in_host(self: &Arc<Self>, id: &str) -> bool {
        self.refresh_if_stale();
        let low = id.trim().to_ascii_lowercase();
        let bare = low.split_once(':').map(|(_, r)| r).unwrap_or(&low);
        self.cache
            .lock()
            .map(|g| {
                g.not_fully_idle_ids.contains(&low)
                    || g.not_fully_idle_ids.contains(bare)
                    || g.active_lock_ids.contains(bare)
            })
            .unwrap_or(false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[link(name = "sqlite3")]
    extern "C" {
        fn sqlite3_exec(
            db: *mut Sqlite3,
            sql: *const c_char,
            cb: Option<unsafe extern "C" fn(*mut std::os::raw::c_void, c_int, *mut *mut c_char, *mut *mut c_char) -> c_int>,
            arg: *mut std::os::raw::c_void,
            errmsg: *mut *mut c_char,
        ) -> c_int;
    }

    fn create_test_db(path: &Path, sql: &str) {
        if let Some(p) = path.parent() {
            fs::create_dir_all(p).unwrap();
        }
        let c_path = CString::new(path.to_string_lossy().as_bytes()).unwrap();
        let mut db: *mut Sqlite3 = ptr::null_mut();
        let rc = unsafe { sqlite3_open_v2(c_path.as_ptr(), &mut db, 0x0000_0002 | 0x0000_0004, ptr::null()) };
        assert_eq!(rc, SQLITE_OK);
        let c_sql = CString::new(sql).unwrap();
        let rc2 = unsafe { sqlite3_exec(db, c_sql.as_ptr(), None, ptr::null_mut(), ptr::null_mut()) };
        assert_eq!(rc2, SQLITE_OK);
        unsafe { sqlite3_close(db) };
    }

    #[test]
    fn reads_a_write_ahead_database_whose_app_has_quit() {
        let dir = std::env::temp_dir().join(format!("xdive wal {}", std::process::id()));
        let db = dir.join("closed 100%.db");
        create_test_db(&db, "PRAGMA journal_mode=WAL; CREATE TABLE t (title TEXT); INSERT INTO t VALUES ('Kept');");
        // Apple's SQLite can keep these beside a closed database; the case here is an app that removed them.
        for side in ["-wal", "-shm"] {
            let _ = fs::remove_file(dir.join(format!("closed 100%.db{side}")));
        }
        let rows = RoSqlite::open_ro(&db).unwrap().query_rows("SELECT title FROM t");
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0]["title"], "Kept");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_connection_is_a_reason_to_look_and_a_file_is_read_again_only_when_it_changed() {
        let home = std::env::temp_dir().join(format!("xdive-title-beat-{}", std::process::id()));
        let _ = fs::remove_dir_all(&home);
        fs::create_dir_all(home.join(".claude/projects/xdive")).unwrap();
        let file = home.join(".claude/projects/xdive/chat-1.jsonl");
        let write = |title: &str, at: u64| {
            fs::write(&file, format!("{{\"type\":\"custom-title\",\"customTitle\":\"{title}\"}}\n")).unwrap();
            File::options().append(true).open(&file).unwrap().set_modified(UNIX_EPOCH + Duration::from_secs(at)).unwrap();
        };
        let resolver = Arc::new(TitleResolver::new(home.clone()));
        let title = || resolver.lookup_title(Some("chat-1"), None, None).unwrap().title;
        let look_now = || resolver.cache.lock().unwrap().good_until = None;
        write("First", 1_000);
        assert_eq!(title(), "First");
        write("Second", 2_000);
        assert_eq!(title(), "First", "not looked at before the next beat");
        look_now();
        assert_eq!(title(), "Second");
        write("Not written, says its time", 2_000);
        look_now();
        assert_eq!(title(), "Second");

        let left = || resolver.cache.lock().unwrap().good_until.unwrap().saturating_duration_since(Instant::now());
        assert!(left() > Duration::from_secs(2));
        resolver.look_soon();
        let soon = resolver.cache.lock().unwrap().good_until;
        assert!(left() <= Duration::from_secs(2));
        resolver.look_soon();
        assert_eq!(resolver.cache.lock().unwrap().good_until, soon, "more of them don't put it off");
        let _ = fs::remove_dir_all(&home);
    }

    /// Thousands of chat files take a second on a busy computer. Nobody waits for that but the very first.
    #[test]
    fn whoever_asks_while_xdive_looks_again_gets_what_was_known() {
        let home = std::env::temp_dir().join(format!("xdive-title-known-{}", std::process::id()));
        let _ = fs::remove_dir_all(&home);
        fs::create_dir_all(home.join(".claude/projects/xdive")).unwrap();
        let file = home.join(".claude/projects/xdive/chat-1.jsonl");
        let write = |title: &str| fs::write(&file, format!("{{\"type\":\"custom-title\",\"customTitle\":\"{title}\"}}\n")).unwrap();
        let resolver = Arc::new(TitleResolver::new(home.clone()));
        let title = || resolver.lookup_title(Some("chat-1"), None, None).unwrap().title;
        write("First");
        assert_eq!(title(), "First");
        write("The second");
        let one_look = resolver.tails.lock().unwrap(); // somebody looks, and it takes long
        let due = Some(Instant::now());
        resolver.cache.lock().unwrap().good_until = due;
        for _ in 0..3 {
            assert_eq!(title(), "First");
        }
        assert_eq!(resolver.cache.lock().unwrap().good_until, due, "nobody begins another look beside it, and the next one is still due");
        drop(one_look);
        title(); // begins it
        // A connection that comes meanwhile is looked for soon, not only at the next beat.
        resolver.look_soon();
        let soon = resolver.cache.lock().unwrap().good_until;
        assert!(soon.unwrap() <= Instant::now() + Duration::from_secs(2));
        let known = || resolver.cache.lock().unwrap().titles_by_key["chat-1"].title.clone();
        let until = Instant::now() + Duration::from_secs(60);
        while known() != "The second" && Instant::now() < until {
            thread::sleep(Duration::from_millis(10));
        }
        assert_eq!((known().as_str(), resolver.cache.lock().unwrap().good_until), ("The second", soon));
        let _ = fs::remove_dir_all(&home);
    }

    #[test]
    fn a_thread_and_its_helper_can_have_ids_with_the_same_ending() {
        let dir = std::env::temp_dir().join(format!("xdive-thread-ids-{}", std::process::id()));
        let db = dir.join("threads.sqlite");
        create_test_db(&db, "CREATE TABLE chats(thread_id, provider_thread_id, parent_id);
            INSERT INTO chats VALUES ('launch:one', 'native-thread:run:one', NULL),
                ('thread:helper:one', 'native-thread:other:one', 'launch:one'), ('waiting:one', NULL, NULL)");
        let source = serde_json::json!({ "kind": "sqlite_ro", "db_path": db, "query": "SELECT * FROM chats" });
        let titles = Arc::new(TitleResolver::with_sources(dir.clone(), vec![source]));
        for id in ["launch:one", "t3:launch:one", "session:launch:one", "run:one", "agy:run:one", "native-thread:run:one"] {
            assert_eq!(titles.t3_thread_id_for(id).as_deref(), Some("launch:one"), "{id}");
        }
        assert_eq!(titles.t3_thread_id_for("session:other:one").as_deref(), Some("thread:helper:one"));
        assert_eq!(titles.started_in("t3:thread:helper:one").as_deref(), Some("t3:launch:one"));
        assert_eq!(titles.t3_thread_id_for("waiting:one").as_deref(), Some("waiting:one"));
        assert_eq!(titles.t3_thread_id_for("unrelated:run:one"), None);
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn a_chat_stands_where_its_newest_run_left_it() {
        let dir = std::env::temp_dir().join(format!("xdive-newest-run-{}", std::process::id()));
        let db = dir.join("statev2.sqlite");
        create_test_db(
            &db,
            r#"
            CREATE TABLE orchestration_v2_projection_threads (
                thread_id TEXT PRIMARY KEY, title TEXT, updated_at TEXT, deleted_at TEXT, archived_at TEXT, default_provider TEXT, payload_json TEXT
            );
            CREATE TABLE orchestration_v2_projection_run_attempts (attempt_id TEXT PRIMARY KEY, thread_id TEXT, status TEXT, payload_json TEXT);
            INSERT INTO orchestration_v2_projection_threads VALUES
                ('works', 'Works now', '2', NULL, NULL, 'codex', '{}'), ('rests', 'Rests now', '1', NULL, NULL, 'codex', '{}');
            INSERT INTO orchestration_v2_projection_run_attempts VALUES
                ('a1', 'works', 'completed', '{"nativeThreadId":"w"}'), ('b1', 'rests', 'running', '{"nativeThreadId":"r"}'),
                ('a2', 'works', 'running', '{"nativeThreadId":"w"}'), ('b2', 'rests', 'completed', '{"nativeThreadId":"r"}');
            "#,
        );
        let source = embedded_title_sources().into_iter().find(|source| source["id"] == "t3-statev2-sqlite").unwrap();
        let rows = RoSqlite::open_ro(&db).unwrap().query_rows(source["query"].as_str().unwrap());
        let stand: Vec<_> = rows.iter().map(|row| (row["title"].as_str(), row["status"].as_str())).collect();
        assert_eq!(stand, [("Works now", "running"), ("Rests now", "completed")]);

        let look = |change: fn(&mut Value)| {
            let mut source = source.clone();
            source["db_path"] = db.to_str().unwrap().into();
            change(&mut source);
            Arc::new(TitleResolver::with_sources(dir.clone(), vec![source]))
        };
        let resolver = look(|_| {});
        for (name, at_work) in [("t3:works", Some(true)), ("session:w", Some(true)), ("agy:W", Some(true)), ("t3:rests", Some(false)), ("r", Some(false)), ("t3:nobody", None)] {
            assert_eq!(resolver.at_work(name), at_work, "{name}");
        }
        // Which statuses mean work is the source's to say. One that doesn't say it knows nothing about it.
        assert_eq!(look(|source| source["at_work"] = serde_json::json!(["completed"])).at_work("t3:rests"), Some(true));
        assert_eq!(look(|source| drop(source.as_object_mut().unwrap().remove("at_work"))).at_work("t3:works"), None);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn resolves_t3_antigravity_claude_and_codex_titles_and_registers_aliases() {
        let nonce = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let home = std::env::temp_dir().join(format!("xdive-title-resolver-{nonce}"));
        fs::create_dir_all(&home).unwrap();

        // 1. T3 statev2.sqlite (priority 100)
        create_test_db(
            &home.join(".t3/userdata/statev2.sqlite"),
            r#"
            CREATE TABLE orchestration_v2_projection_threads (
                thread_id TEXT PRIMARY KEY, title TEXT, updated_at TEXT, deleted_at TEXT, archived_at TEXT, default_provider TEXT, payload_json TEXT
            );
            CREATE TABLE orchestration_v2_projection_run_attempts (
                attempt_id TEXT PRIMARY KEY, thread_id TEXT, status TEXT, payload_json TEXT
            );
            INSERT INTO orchestration_v2_projection_threads VALUES
                ('5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d', 'neon lead for lots of stuff', '2026-12-22T20:00:00Z', NULL, NULL, 'antigravity', '{"modelSelection":{"model":"gemini-4-neon"},"lineage":{"parentThreadId":"thread-0"}}');
            INSERT INTO orchestration_v2_projection_run_attempts VALUES
                ('att-1', '5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d', 'idle', '{"nativeThreadId":"native-thread:7540c7ed-33d6-49d5-afe5-806169cb5839"}');
            -- Newer chats in which nothing was said yet take nobody's place.
            WITH RECURSIVE empty(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM empty WHERE n < 300)
            INSERT INTO orchestration_v2_projection_threads SELECT 'empty-' || n, 'New chat', '2026-12-23T00:00:00Z', NULL, NULL, 'codex', '{}' FROM empty;
            "#,
        );

        // 2. Antigravity conversation_summaries.db (priority 80)
        create_test_db(
            &home.join(".gemini/antigravity/conversation_summaries.db"),
            r#"
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY, title TEXT, status TEXT,
                not_fully_idle INTEGER, killed INTEGER, parent_conversation_id TEXT, last_modified_time INTEGER
            );
            INSERT INTO conversation_summaries VALUES
                ('7540c7ed-33d6-49d5-afe5-806169cb5839', 'Setting Up Gemini Neon', 'idle', 1, 0, NULL, 1766400000);
            "#,
        );

        // 3. Claude JSONL tail (custom-title beats ai-title)
        let claude_dir = home.join(".claude/projects/xdive");
        fs::create_dir_all(&claude_dir).unwrap();
        fs::write(
            claude_dir.join("2a751e34-1111-2222-3333-444444444444.jsonl"),
            "{\"type\":\"ai-title\",\"aiTitle\":\"Auto AI Title\"}\n{\"type\":\"custom-title\",\"customTitle\":\"Custom Renamed Claude\"}\n",
        )
        .unwrap();

        // 4. Codex state_5.sqlite + lock
        create_test_db(
            &home.join(".codex/state_5.sqlite"),
            r#"
            CREATE TABLE threads (id TEXT PRIMARY KEY, title TEXT, cwd TEXT, updated_at INTEGER, model_provider TEXT);
            INSERT INTO threads VALUES ('01a29e6d-1111-2222-3333-444444444444', 'Fix all service tests right now\nSecond line details', '/tmp/xdive', 1766400000, 'openai');
            "#,
        );
        fs::create_dir_all(home.join(".codex/thread-writer-locks")).unwrap();
        fs::write(home.join(".codex/thread-writer-locks/01a29e6d-1111-2222-3333-444444444444.lock"), "1").unwrap();

        let resolver = Arc::new(TitleResolver::new(home.clone()));

        // T3 title (prio 100) wins over Antigravity summary title (prio 80) for 7540c7ed
        let t_agy = resolver
            .lookup_title(Some("7540c7ed-33d6-49d5-afe5-806169cb5839"), None, None)
            .unwrap();
        assert_eq!(t_agy.title, "neon lead for lots of stuff");
        assert!(resolver.is_open_in_host("agy:7540c7ed-33d6-49d5-afe5-806169cb5839"));

        assert_eq!(
            resolver.t3_thread_id_for("agy:7540c7ed-33d6-49d5-afe5-806169cb5839").as_deref(),
            Some("5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d")
        );
        assert_eq!(
            resolver.t3_thread_id_for("7540c7ed-33d6-49d5-afe5-806169cb5839").as_deref(),
            Some("5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d")
        );
        assert_eq!(resolver.t3_thread_id_for("agy:unknown-id"), None);
        assert_eq!(resolver.started_in("t3:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d").as_deref(), Some("t3:thread-0"));
        assert_eq!(resolver.started_in("agy:7540c7ed-33d6-49d5-afe5-806169cb5839"), None);
        assert_eq!(resolver.model_provider_of("session:01a29e6d-1111-2222-3333-444444444444").as_deref(), Some("openai"));
        assert_eq!(resolver.model_provider_of("t3:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d"), None);

        let t_claude = resolver
            .lookup_title(Some("2a751e34-1111-2222-3333-444444444444"), None, None)
            .unwrap();
        assert_eq!(t_claude.title, "Custom Renamed Claude");

        let t_codex = resolver
            .lookup_title(Some("01a29e6d-1111-2222-3333-444444444444"), None, None)
            .unwrap();
        assert_eq!(t_codex.title, "Fix all service tests right now");
        assert!(resolver.is_open_in_host("codex:01a29e6d-1111-2222-3333-444444444444"));

        let _ = fs::remove_dir_all(&home);
    }
}
