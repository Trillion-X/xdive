//! Per-app user notes store attached when reading or acting on an application.
//!
//! Full parity with `app_notes.py` + 100% JSON contract compatibility with
//! `AppNotesModel.swift` / `XdiveCore/AppNotes.swift`:
//! - Up to `MAX_APPS` (10) apps, `MAX_LINES` (5) lines per app, `MAX_CHARS` (200) per line.
//! - Case- and `.app`/`.exe` suffix-insensitive app matching (`app_key`).
//! - Owner-only directory (`0o700`) and lock file (`0o600`) with `flock(LOCK_EX)`.
//! - Atomic temporary file write + rename (`fsync` + `rename`), unlinking when empty.
//! - Sub-millisecond search & ranking across apps and note lines.

use crate::error::ScreenReadError;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

#[cfg(unix)]
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
#[cfg(unix)]
use std::os::unix::io::AsRawFd;

pub const FILE_NAME: &str = "app-notes.json";
pub const MAX_APPS: usize = 10;
pub const MAX_LINES: usize = 5;
pub const MAX_CHARS: usize = 200;
pub const MAX_APP_NAME: usize = 256;
pub const SCHEMA_VERSION: i64 = 1;

/// Exact JSON answer contract decoded by `XdiveCore/AppNotes.swift` (`AppNotes.Answer`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppNotesAnswer {
    pub ok: bool,
    pub error: Option<String>,
    pub app: Option<String>,
    pub apps: BTreeMap<String, Vec<String>>,
    pub enabled: bool,
}

impl AppNotesAnswer {
    pub fn ok_result(app: Option<String>, apps: BTreeMap<String, Vec<String>>, enabled: bool) -> Self {
        Self {
            ok: true,
            error: None,
            app,
            apps,
            enabled,
        }
    }

    pub fn err_result(
        error: impl Into<String>,
        app: Option<String>,
        apps: BTreeMap<String, Vec<String>>,
        enabled: bool,
    ) -> Self {
        Self {
            ok: false,
            error: Some(error.into()),
            app,
            apps,
            enabled,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AppNoteSearchHit {
    pub app: String,
    pub note: String,
    pub line_index: usize,
    pub score: f64,
}

/// Check if a Unicode character is printable in the same sense as Python `str.isprintable()`.
pub fn is_char_printable(c: char) -> bool {
    if c == ' ' {
        return true;
    }
    if c.is_control() {
        return false;
    }
    // Reject line/paragraph separators, zero-width / format controls (Cf), surrogates, private use
    if matches!(
        c,
        '\u{00A0}' // NBSP is printable in Python, wait: Python '\u00a0'.isprintable() is False!
            | '\u{00AD}'
            | '\u{061C}'
            | '\u{180E}'
            | '\u{200B}'..='\u{200F}'
            | '\u{2028}'..='\u{202F}'
            | '\u{205F}'..='\u{206F}'
            | '\u{3000}'
            | '\u{FEFF}'
    ) {
        return false;
    }
    !c.is_whitespace()
}

pub fn is_str_printable(s: &str) -> bool {
    s.chars().all(is_char_printable)
}

/// Case- and suffix-normalized key for matching app names (`.app` / `.exe` ignored).
pub fn app_key(name: &str) -> String {
    let mut key = name.trim().to_lowercase();
    for suffix in [".app", ".exe"] {
        if let Some(stripped) = key.strip_suffix(suffix) {
            key = stripped.to_string();
        }
    }
    key.trim().to_string()
}

/// Return localized shown name if `app` matches a running app's bundle name but not its shown name.
pub fn shown_name_hint<'a>(app: &str, running: &'a [(String, String)]) -> Option<&'a str> {
    let key = app_key(app);
    if key.is_empty() {
        return None;
    }
    for (bundle, shown) in running {
        if app_key(bundle) == key && app_key(shown) != key {
            return Some(shown.as_str());
        }
    }
    None
}

/// Filter & sort running regular app names matching `AppNotes.choices` in Swift.
pub fn running_app_choices(running: &[(Option<String>, bool)], own: Option<&str>) -> Vec<String> {
    let mut seen = std::collections::HashSet::new();
    let mut out = Vec::new();
    for (name_opt, regular) in running {
        if !*regular {
            continue;
        }
        let Some(raw) = name_opt.as_deref() else {
            continue;
        };
        let trimmed = raw.trim();
        if trimmed.is_empty() || own == Some(trimmed) {
            continue;
        }
        if seen.insert(trimmed.to_lowercase()) {
            out.push(trimmed.to_string());
        }
    }
    out.sort_by(|a, b| {
        a.to_lowercase()
            .cmp(&b.to_lowercase())
            .then_with(|| a.cmp(b))
    });
    out
}

pub fn check_app(name: &str) -> Result<String, ScreenReadError> {
    if app_key(name).is_empty() {
        return Err(ScreenReadError::EmptyAppName);
    }
    let trimmed = name.trim();
    if trimmed.chars().count() > MAX_APP_NAME || !is_str_printable(trimmed) {
        return Err(ScreenReadError::InvalidAppName {
            max_chars: MAX_APP_NAME,
        });
    }
    Ok(trimmed.to_string())
}

pub fn check_line(line: &str) -> Result<String, ScreenReadError> {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return Err(ScreenReadError::EmptyNote);
    }
    if !is_str_printable(trimmed) {
        return Err(ScreenReadError::NonPrintableNote);
    }
    if trimmed.chars().count() > MAX_CHARS {
        return Err(ScreenReadError::NoteTooLong {
            max_chars: MAX_CHARS,
        });
    }
    Ok(trimmed.to_string())
}

fn expand_tilde(path: &Path) -> PathBuf {
    if let Some(s) = path.to_str() {
        if let Some(rest) = s.strip_prefix("~/") {
            if let Ok(home) = std::env::var("HOME") {
                return PathBuf::from(home).join(rest);
            }
        } else if s == "~" {
            if let Ok(home) = std::env::var("HOME") {
                return PathBuf::from(home);
            }
        }
    }
    path.to_path_buf()
}

struct FileLockGuard {
    _file: File,
}

#[cfg(unix)]
impl Drop for FileLockGuard {
    fn drop(&mut self) {
        unsafe {
            libc::flock(self._file.as_raw_fd(), libc::LOCK_UN);
        }
    }
}

#[derive(Debug, Clone)]
pub struct AppNotesStore {
    pub path: PathBuf,
}

impl AppNotesStore {
    pub fn new(path: impl AsRef<Path>) -> Self {
        Self {
            path: expand_tilde(path.as_ref()),
        }
    }

    pub fn in_data_dir(data_dir: impl AsRef<Path>) -> Self {
        Self::new(expand_tilde(data_dir.as_ref()).join(FILE_NAME))
    }

    fn lock_path(&self) -> PathBuf {
        let mut os = self.path.as_os_str().to_os_string();
        os.push(".lock");
        PathBuf::from(os)
    }

    fn acquire_lock(&self) -> Result<FileLockGuard, ScreenReadError> {
        if let Some(parent) = self.path.parent() {
            #[cfg(unix)]
            {
                fs::DirBuilder::new()
                    .recursive(true)
                    .mode(0o700)
                    .create(parent)
                    .map_err(|e| ScreenReadError::StorageIo {
                        message: format!("failed to create directory {}: {e}", parent.display()),
                    })?;
            }
            #[cfg(not(unix))]
            {
                fs::create_dir_all(parent).map_err(|e| ScreenReadError::StorageIo {
                    message: format!("failed to create directory {}: {e}", parent.display()),
                })?;
            }
        }

        let lock_file_path = self.lock_path();
        let mut opts = OpenOptions::new();
        opts.create(true).read(true).write(true);
        #[cfg(unix)]
        opts.mode(0o600);
        let file = opts.open(&lock_file_path).map_err(|e| ScreenReadError::StorageIo {
            message: format!("failed to open lock file {}: {e}", lock_file_path.display()),
        })?;

        #[cfg(unix)]
        {
            let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) };
            if rc != 0 {
                return Err(ScreenReadError::LockContention {
                    message: "another program kept the per-app notes locked; try again".to_string(),
                });
            }
        }

        Ok(FileLockGuard { _file: file })
    }

    fn read_unlocked(&self) -> Result<BTreeMap<String, Vec<String>>, ScreenReadError> {
        let raw_text = match fs::read_to_string(&self.path) {
            Ok(s) => s,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(BTreeMap::new()),
            Err(e) => {
                return Err(ScreenReadError::CorruptStore {
                    path: self.path.display().to_string(),
                    reason: e.to_string(),
                });
            }
        };

        let val: serde_json::Value =
            serde_json::from_str(&raw_text).map_err(|e| ScreenReadError::CorruptStore {
                path: self.path.display().to_string(),
                reason: e.to_string(),
            })?;

        let obj = val.as_object().ok_or_else(|| ScreenReadError::CorruptStore {
            path: self.path.display().to_string(),
            reason: "no apps table".to_string(),
        })?;

        let apps_val = obj.get("apps").and_then(|v| v.as_object()).ok_or_else(|| {
            ScreenReadError::CorruptStore {
                path: self.path.display().to_string(),
                reason: "no apps table".to_string(),
            }
        })?;

        if let Some(ver_val) = obj.get("version") {
            let Some(v) = ver_val.as_i64() else {
                return Err(ScreenReadError::UnsupportedVersion {
                    path: self.path.display().to_string(),
                    version: -1,
                });
            };
            if v != SCHEMA_VERSION {
                return Err(ScreenReadError::UnsupportedVersion {
                    path: self.path.display().to_string(),
                    version: v,
                });
            }
        }

        let mut out = BTreeMap::new();
        for (raw_name, raw_lines) in apps_val {
            if out.len() >= MAX_APPS {
                break;
            }
            let Some(arr) = raw_lines.as_array() else {
                continue;
            };
            let Ok(name) = check_app(raw_name) else {
                continue;
            };
            let mut kept = Vec::new();
            for item in arr {
                if kept.len() >= MAX_LINES {
                    break;
                }
                if let Some(s) = item.as_str() {
                    if let Ok(clean) = check_line(s) {
                        kept.push(clean);
                    }
                }
            }
            if !kept.is_empty() {
                out.insert(name, kept);
            }
        }

        Ok(out)
    }

    fn unlink_unlocked(&self) -> Result<(), ScreenReadError> {
        match fs::remove_file(&self.path) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(ScreenReadError::StorageIo {
                message: format!("failed to remove {}: {e}", self.path.display()),
            }),
        }
    }

    fn write_unlocked(&self, notes: &BTreeMap<String, Vec<String>>) -> Result<(), ScreenReadError> {
        if notes.is_empty() {
            return self.unlink_unlocked();
        }
        let parent = self
            .path
            .parent()
            .unwrap_or_else(|| Path::new("."));
        let pid = std::process::id();
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let file_name = self
            .path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or(FILE_NAME);
        let tmp_path = parent.join(format!("{file_name}.{pid}.{nanos}.tmp"));

        let payload = serde_json::json!({
            "version": SCHEMA_VERSION,
            "apps": notes,
        });
        let serialized =
            serde_json::to_string_pretty(&payload).map_err(|e| ScreenReadError::StorageIo {
                message: e.to_string(),
            })?;

        let mut opts = OpenOptions::new();
        opts.create_new(true).write(true);
        #[cfg(unix)]
        opts.mode(0o600);

        let write_res = (|| -> std::io::Result<()> {
            let mut f = opts.open(&tmp_path)?;
            f.write_all(serialized.as_bytes())?;
            f.sync_all()?;
            #[cfg(unix)]
            {
                let _ = fs::set_permissions(&tmp_path, fs::Permissions::from_mode(0o600));
            }
            fs::rename(&tmp_path, &self.path)?;
            Ok(())
        })();

        if let Err(e) = write_res {
            let _ = fs::remove_file(&tmp_path);
            return Err(ScreenReadError::StorageIo {
                message: format!("atomic write to {} failed: {e}", self.path.display()),
            });
        }
        Ok(())
    }

    pub fn all(&self) -> Result<BTreeMap<String, Vec<String>>, ScreenReadError> {
        self.read_unlocked()
    }

    pub fn for_app(&self, name: &str) -> Option<(String, Vec<String>)> {
        let target_key = app_key(name);
        if target_key.is_empty() {
            return None;
        }
        let notes = self.read_unlocked().ok()?;
        for (stored, lines) in notes {
            if app_key(&stored) == target_key {
                return Some((stored, lines));
            }
        }
        None
    }

    pub fn add(&self, app: &str, line: &str) -> Result<(String, Vec<String>), ScreenReadError> {
        let clean_app = check_app(app)?;
        let clean_line = check_line(line)?;
        let target_key = app_key(&clean_app);

        let _guard = self.acquire_lock()?;
        let mut notes = self.read_unlocked()?;
        let stored_key = notes
            .keys()
            .find(|k| app_key(k) == target_key)
            .cloned();

        let stored = match stored_key {
            Some(existing) => existing,
            None => {
                if notes.len() >= MAX_APPS {
                    return Err(ScreenReadError::MaxAppsReached { max_apps: MAX_APPS });
                }
                notes.insert(clean_app.clone(), Vec::new());
                clean_app
            }
        };

        let entry = notes.get_mut(&stored).expect("inserted or existing key");
        if entry.iter().any(|l| l == &clean_line) {
            return Err(ScreenReadError::DuplicateNote { app: stored });
        }
        if entry.len() >= MAX_LINES {
            return Err(ScreenReadError::MaxLinesReached {
                app: stored,
                max_lines: MAX_LINES,
            });
        }
        entry.push(clean_line);
        let updated = entry.clone();
        self.write_unlocked(&notes)?;
        Ok((stored, updated))
    }

    pub fn remove(&self, app: &str) -> Result<Option<String>, ScreenReadError> {
        let target_key = app_key(app);
        if target_key.is_empty() {
            return Ok(None);
        }
        let _guard = self.acquire_lock()?;
        let mut notes = self.read_unlocked()?;
        let Some(stored) = notes.keys().find(|k| app_key(k) == target_key).cloned() else {
            return Ok(None);
        };
        notes.remove(&stored);
        self.write_unlocked(&notes)?;
        Ok(Some(stored))
    }

    pub fn clear(&self) -> Result<(), ScreenReadError> {
        let _guard = self.acquire_lock()?;
        self.unlink_unlocked()
    }

    /// Search & rank stored per-app notes by query relevance (exact app match > prefix > note substring > token overlap).
    pub fn search(&self, query: &str, limit: usize) -> Result<Vec<AppNoteSearchHit>, ScreenReadError> {
        let notes = self.read_unlocked()?;
        let q = query.trim().to_lowercase();
        let q_key = app_key(&q);
        let tokens: Vec<&str> = q
            .split(|c: char| !c.is_alphanumeric())
            .filter(|t| !t.is_empty())
            .collect();

        let mut hits = Vec::new();
        for (app, lines) in &notes {
            let a_low = app.to_lowercase();
            let a_key = app_key(app);
            for (idx, line) in lines.iter().enumerate() {
                let l_low = line.to_lowercase();
                let score = if q.is_empty() {
                    1.0
                } else {
                    let mut s = 0.0;
                    if !q_key.is_empty() && a_key == q_key {
                        s += 10.0;
                    } else if !q_key.is_empty() && a_key.starts_with(&q_key) {
                        s += 6.0;
                    } else if a_low.contains(&q) {
                        s += 4.0;
                    }
                    if l_low.contains(&q) {
                        s += 5.0;
                    }
                    if !tokens.is_empty() {
                        let matched = tokens
                            .iter()
                            .filter(|t| a_low.contains(*t) || l_low.contains(*t))
                            .count();
                        if matched > 0 {
                            s += 3.0 * (matched as f64 / tokens.len() as f64);
                        }
                    }
                    s
                };
                if score > 0.0 {
                    hits.push(AppNoteSearchHit {
                        app: app.clone(),
                        note: line.clone(),
                        line_index: idx,
                        score: (score * 1000.0).round() / 1000.0,
                    });
                }
            }
        }
        hits.sort_by(|a, b| {
            b.score
                .partial_cmp(&a.score)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then_with(|| a.app.cmp(&b.app))
                .then_with(|| a.line_index.cmp(&b.line_index))
        });
        if limit > 0 && hits.len() > limit {
            hits.truncate(limit);
        }
        Ok(hits)
    }

    /// Execute a command matching `xdive.cli notes --json <list|add|remove|clear>` and return
    /// the exact `AppNotesAnswer` shape consumed by `AppNotesModel.swift`.
    pub fn run_answer_op(&self, op: &str, app: Option<&str>, note: Option<&str>, enabled: bool) -> AppNotesAnswer {
        match op {
            "list" => match self.all() {
                Ok(apps) => AppNotesAnswer::ok_result(None, apps, enabled),
                Err(e) => AppNotesAnswer::err_result(e.to_string(), None, BTreeMap::new(), enabled),
            },
            "add" => {
                let app_str = app.unwrap_or("");
                let note_str = note.unwrap_or("");
                match self.add(app_str, note_str) {
                    Ok((stored, _)) => {
                        let apps = self.all().unwrap_or_default();
                        AppNotesAnswer::ok_result(Some(stored), apps, enabled)
                    }
                    Err(e) => {
                        let apps = self.all().unwrap_or_default();
                        AppNotesAnswer::err_result(e.to_string(), None, apps, enabled)
                    }
                }
            }
            "remove" => {
                let app_str = app.unwrap_or("");
                match self.remove(app_str) {
                    Ok(removed) => {
                        let apps = self.all().unwrap_or_default();
                        AppNotesAnswer::ok_result(removed, apps, enabled)
                    }
                    Err(e) => {
                        let apps = self.all().unwrap_or_default();
                        AppNotesAnswer::err_result(e.to_string(), None, apps, enabled)
                    }
                }
            }
            "clear" => match self.clear() {
                Ok(()) => AppNotesAnswer::ok_result(None, BTreeMap::new(), enabled),
                Err(e) => {
                    let apps = self.all().unwrap_or_default();
                    AppNotesAnswer::err_result(e.to_string(), None, apps, enabled)
                }
            },
            other => {
                let apps = self.all().unwrap_or_default();
                AppNotesAnswer::err_result(
                    format!("unknown notes operation: {other}"),
                    None,
                    apps,
                    enabled,
                )
            }
        }
    }
}
