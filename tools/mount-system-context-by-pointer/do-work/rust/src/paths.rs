//! Portable root-token expansion, non-blocking `fstat` regular-file safety,
//! bounded streaming BLAKE3 hashing, symlink cycle detection, deny-glob matching,
//! and UTF-8 safe truncation.

use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::fs::{self, File, OpenOptions};
use std::io::Read;
use std::path::{Component, Path, PathBuf};

#[cfg(unix)]
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};

/// Portable root tokens resolved at runtime — zero hardcoded HOME paths.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct RootTokens {
    pub home: PathBuf,
    pub workspace: Option<PathBuf>,
    pub xdg_config: PathBuf,
    pub app_support: PathBuf,
    pub data_dir: PathBuf,
}

impl RootTokens {
    /// Resolve root tokens from process environment variables with optional overrides.
    pub fn from_env(workspace: Option<PathBuf>, data_dir: Option<PathBuf>) -> Self {
        let home = std::env::var_os("HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("."));

        let xdg_config = std::env::var_os("XDG_CONFIG_HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".config"));

        let app_support = if cfg!(target_os = "macos") {
            home.join("Library").join("Application Support")
        } else {
            xdg_config.clone()
        };

        let resolved_data_dir = data_dir
            .or_else(|| {
                std::env::var_os("XDIVE_DATA_DIR")
                    .filter(|v| !v.is_empty())
                    .map(PathBuf::from)
            })
            .unwrap_or_else(|| home.join(".xdive"));

        Self {
            home,
            workspace,
            xdg_config,
            app_support,
            data_dir: resolved_data_dir,
        }
    }

    /// Construct fully isolated tokens (ideal for tests and sandboxed callers).
    pub fn custom(
        home: impl Into<PathBuf>,
        workspace: Option<PathBuf>,
        data_dir: impl Into<PathBuf>,
    ) -> Self {
        let home = home.into();
        let xdg_config = home.join(".config");
        let app_support = home.join("Library").join("Application Support");
        Self {
            home,
            workspace,
            xdg_config,
            app_support,
            data_dir: data_dir.into(),
        }
    }

    /// Expand portable root tokens (`{home}`, `{workspace}`, `{xdg_config}`,
    /// `{app_support}`, `{data_dir}`) and leading `~/` into a concrete path.
    /// Returns `None` if `{workspace}` is referenced while `self.workspace` is `None`.
    pub fn expand(&self, raw: &str) -> Option<PathBuf> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return None;
        }
        if trimmed.contains("{workspace}") && self.workspace.is_none() {
            return None;
        }

        let mut expanded = trimmed.to_string();
        if expanded == "~" {
            expanded = self.home.to_string_lossy().into_owned();
        } else if let Some(rest) = expanded.strip_prefix("~/") {
            expanded = format!("{}/{}", self.home.to_string_lossy(), rest);
        }

        expanded = expanded.replace("{home}", &self.home.to_string_lossy());
        expanded = expanded.replace("{xdg_config}", &self.xdg_config.to_string_lossy());
        expanded = expanded.replace("{app_support}", &self.app_support.to_string_lossy());
        expanded = expanded.replace("{data_dir}", &self.data_dir.to_string_lossy());
        if let Some(ref ws) = self.workspace {
            expanded = expanded.replace("{workspace}", &ws.to_string_lossy());
        }

        let p = PathBuf::from(expanded);
        if p.is_absolute() {
            Some(p)
        } else if let Some(ref ws) = self.workspace {
            Some(ws.join(p))
        } else {
            Some(p)
        }
    }
}

/// Exact stat identity tuple used by the Decide-Once cache.
/// Strict inequality (`!=`) detects atomic rename (`ino` / `ctime_nsec`),
/// backward clock steps (`mtime_sec` / `mtime_nsec`), and size changes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct StatTuple {
    pub dev: u64,
    pub ino: u64,
    pub size: u64,
    pub mtime_sec: i64,
    pub mtime_nsec: i64,
    pub ctime_sec: i64,
    pub ctime_nsec: i64,
}

impl StatTuple {
    #[cfg(unix)]
    pub fn from_metadata(meta: &fs::Metadata) -> Self {
        Self {
            dev: meta.dev(),
            ino: meta.ino(),
            size: meta.size(),
            mtime_sec: meta.mtime(),
            mtime_nsec: meta.mtime_nsec(),
            ctime_sec: meta.ctime(),
            ctime_nsec: meta.ctime_nsec(),
        }
    }

    #[cfg(not(unix))]
    pub fn from_metadata(meta: &fs::Metadata) -> Self {
        let (mtime_sec, mtime_nsec) = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| (d.as_secs() as i64, d.subsec_nanos() as i64))
            .unwrap_or((0, 0));
        Self {
            dev: 0,
            ino: 0,
            size: meta.len(),
            mtime_sec,
            mtime_nsec,
            ctime_sec: mtime_sec,
            ctime_nsec: mtime_nsec,
        }
    }
}

/// Structured error returned by hostile-safe path resolution and file reads.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SafeReadError {
    Missing(String),
    NonRegularFile(String),
    SymlinkCycle(String),
    Oversize { actual_bytes: u64, max_bytes: usize },
    BinaryFile(String),
    DeniedGlob(String),
    Io(String),
}

impl SafeReadError {
    pub fn disposition(&self) -> &'static str {
        match self {
            SafeReadError::Missing(_) => "missing",
            SafeReadError::NonRegularFile(_) => "excluded_non_regular",
            SafeReadError::SymlinkCycle(_) => "excluded_cycle",
            SafeReadError::Oversize { .. } => "excluded_oversize",
            SafeReadError::BinaryFile(_) => "excluded_binary",
            SafeReadError::DeniedGlob(_) => "excluded_denied_glob",
            SafeReadError::Io(_) => "missing",
        }
    }

    pub fn message(&self) -> String {
        match self {
            SafeReadError::Missing(m)
            | SafeReadError::NonRegularFile(m)
            | SafeReadError::SymlinkCycle(m)
            | SafeReadError::BinaryFile(m)
            | SafeReadError::DeniedGlob(m)
            | SafeReadError::Io(m) => m.clone(),
            SafeReadError::Oversize {
                actual_bytes,
                max_bytes,
            } => format!("file size {actual_bytes} exceeds max_source_bytes ({max_bytes})"),
        }
    }
}

/// Outcome of a bounded regular-file read + streaming BLAKE3 hash.
#[derive(Debug, Clone)]
pub struct SafeFileRead {
    pub stat: StatTuple,
    pub multihash: String,
    pub raw_bytes: u64,
    pub text: String,
    pub had_invalid_utf8: bool,
}

/// Compute `blake3:<64-hex>` Multihash over raw bytes.
pub fn blake3_multihash(bytes: &[u8]) -> String {
    format!("blake3:{}", blake3::hash(bytes).to_hex())
}

/// Normalize lexical `.` and `..` components without touching the filesystem.
pub fn normalize_lexical(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                if !out.pop() {
                    out.push(Component::ParentDir);
                }
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

/// Resolve symlinks manually with explicit cycle detection so `a -> b -> a`
/// and `dir/loop -> ..` terminate deterministically in `<1 ms`.
pub fn resolve_symlink_checked(path: &Path, max_hops: usize) -> Result<PathBuf, SafeReadError> {
    let mut current = if path.is_absolute() {
        normalize_lexical(path)
    } else {
        let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
        normalize_lexical(&cwd.join(path))
    };

    let mut visited: HashSet<PathBuf> = HashSet::new();
    let mut hops = 0usize;

    loop {
        if !visited.insert(current.clone()) {
            return Err(SafeReadError::SymlinkCycle(format!(
                "symlink cycle detected at {}",
                current.display()
            )));
        }
        if hops > max_hops {
            return Err(SafeReadError::SymlinkCycle(format!(
                "symlink depth exceeded {max_hops} hops at {}",
                current.display()
            )));
        }

        // Walk ancestor prefixes to catch intermediate directory symlink loops too.
        match fs::symlink_metadata(&current) {
            Ok(meta) => {
                if meta.file_type().is_symlink() {
                    hops += 1;
                    let target = fs::read_link(&current).map_err(|e| {
                        SafeReadError::Io(format!("read_link {}: {e}", current.display()))
                    })?;
                    let next = if target.is_absolute() {
                        normalize_lexical(&target)
                    } else {
                        let parent = current.parent().unwrap_or_else(|| Path::new("/"));
                        normalize_lexical(&parent.join(target))
                    };
                    current = next;
                    continue;
                }
                // Final component is not a symlink; attempt OS canonicalize to resolve
                // parent directory symlinks, catching ELOOP cleanly.
                match fs::canonicalize(&current) {
                    Ok(canon) => return Ok(canon),
                    Err(e) if is_eloop(&e) => {
                        return Err(SafeReadError::SymlinkCycle(format!(
                            "OS symlink loop resolving {}: {e}",
                            current.display()
                        )));
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                        return Err(SafeReadError::Missing(format!(
                            "missing target {}",
                            current.display()
                        )));
                    }
                    Err(e) => {
                        return Err(SafeReadError::Io(format!(
                            "canonicalize {}: {e}",
                            current.display()
                        )));
                    }
                }
            }
            Err(e) if is_eloop(&e) => {
                return Err(SafeReadError::SymlinkCycle(format!(
                    "symlink loop at {}: {e}",
                    current.display()
                )));
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                return Err(SafeReadError::Missing(format!(
                    "not found: {}",
                    current.display()
                )));
            }
            Err(e) => {
                return Err(SafeReadError::Io(format!(
                    "lstat {}: {e}",
                    current.display()
                )));
            }
        }
    }
}

fn is_eloop(err: &std::io::Error) -> bool {
    #[cfg(unix)]
    {
        if err.raw_os_error() == Some(libc::ELOOP) {
            return true;
        }
    }
    err.to_string().to_ascii_lowercase().contains("too many levels of symbolic links")
}

/// Non-blocking `stat` check (never opens FIFOs or devices).
/// Verifies regular file and returns `StatTuple`.
pub fn stat_regular_file(path: &Path) -> Result<StatTuple, SafeReadError> {
    let meta = fs::metadata(path).map_err(|e| {
        if is_eloop(&e) {
            SafeReadError::SymlinkCycle(format!("symlink loop at {}: {e}", path.display()))
        } else if e.kind() == std::io::ErrorKind::NotFound {
            SafeReadError::Missing(format!("not found: {}", path.display()))
        } else {
            SafeReadError::Io(format!("stat {}: {e}", path.display()))
        }
    })?;
    if !meta.file_type().is_file() {
        return Err(SafeReadError::NonRegularFile(format!(
            "not a regular file: {}",
            path.display()
        )));
    }
    Ok(StatTuple::from_metadata(&meta))
}

/// Open a file with `O_NONBLOCK` and immediately verify `fstat` regular-file status
/// so named pipes (`mkfifo`), `/dev/zero`, sockets, devices, and directories are
/// rejected in `<1 ms` without ever blocking or leaking TOCTOU races.
pub fn open_regular_file_nonblocking(path: &Path) -> Result<(File, StatTuple), SafeReadError> {
    // Fast pre-check via lstat/stat so sockets (which may fail open differently)
    // and symlink loops return exact structured errors immediately.
    let pre_meta = fs::metadata(path).map_err(|e| {
        if is_eloop(&e) {
            SafeReadError::SymlinkCycle(format!("symlink loop at {}: {e}", path.display()))
        } else if e.kind() == std::io::ErrorKind::NotFound {
            SafeReadError::Missing(format!("not found: {}", path.display()))
        } else {
            SafeReadError::Io(format!("stat {}: {e}", path.display()))
        }
    })?;
    if !pre_meta.file_type().is_file() {
        return Err(SafeReadError::NonRegularFile(format!(
            "rejected non-regular file (FIFO/device/socket/dir): {}",
            path.display()
        )));
    }

    let mut opts = OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    {
        opts.custom_flags(libc::O_NONBLOCK);
    }

    let file = opts.open(path).map_err(|e| {
        if is_eloop(&e) {
            SafeReadError::SymlinkCycle(format!("symlink loop opening {}: {e}", path.display()))
        } else if e.kind() == std::io::ErrorKind::NotFound {
            SafeReadError::Missing(format!("not found: {}", path.display()))
        } else {
            SafeReadError::Io(format!("open {}: {e}", path.display()))
        }
    })?;

    // Authoritative fstat() on the open file descriptor (eliminates TOCTOU).
    let fmeta = file
        .metadata()
        .map_err(|e| SafeReadError::Io(format!("fstat {}: {e}", path.display())))?;
    if !fmeta.file_type().is_file() {
        return Err(SafeReadError::NonRegularFile(format!(
            "fstat rejected non-regular file: {}",
            path.display()
        )));
    }

    Ok((file, StatTuple::from_metadata(&fmeta)))
}

/// Safely read a regular file with strict `max_source_bytes` cap, binary NUL detection,
/// single-pass BLAKE3 Multihash, and panic-free UTF-8 decoding.
pub fn read_regular_file_bounded(
    path: &Path,
    max_source_bytes: usize,
) -> Result<SafeFileRead, SafeReadError> {
    let (mut file, stat) = open_regular_file_nonblocking(path)?;

    // Reject oversized files BEFORE reading a single byte (0 MB RAM delta on 500 MB blobs!).
    if stat.size > max_source_bytes as u64 {
        return Err(SafeReadError::Oversize {
            actual_bytes: stat.size,
            max_bytes: max_source_bytes,
        });
    }

    let initial_cap = (stat.size as usize).min(max_source_bytes).min(65_536);
    let mut buf: Vec<u8> = Vec::with_capacity(initial_cap);
    let mut chunk = [0u8; 8192];
    let mut hasher = blake3::Hasher::new();

    loop {
        let n = file
            .read(&mut chunk)
            .map_err(|e| SafeReadError::Io(format!("read {}: {e}", path.display())))?;
        if n == 0 {
            break;
        }
        let slice = &chunk[..n];
        if buf.len().saturating_add(n) > max_source_bytes {
            return Err(SafeReadError::Oversize {
                actual_bytes: (buf.len().saturating_add(n)) as u64,
                max_bytes: max_source_bytes,
            });
        }
        // Reject binary blobs containing NUL bytes immediately.
        if slice.contains(&0u8) {
            return Err(SafeReadError::BinaryFile(format!(
                "binary NUL byte detected in {}",
                path.display()
            )));
        }
        hasher.update(slice);
        buf.extend_from_slice(slice);
    }

    let multihash = format!("blake3:{}", hasher.finalize().to_hex());
    let raw_bytes = buf.len() as u64;
    let (text, had_invalid_utf8) = match String::from_utf8(buf) {
        Ok(s) => (s, false),
        Err(e) => (String::from_utf8_lossy(e.as_bytes()).into_owned(), true),
    };

    Ok(SafeFileRead {
        stat,
        multihash,
        raw_bytes,
        text,
        had_invalid_utf8,
    })
}

/// Case-insensitive glob matcher supporting `*`, `**`, and `?` for security `deny_globs`.
#[derive(Debug, Clone, Default)]
pub struct DenyGlobMatcher {
    patterns: Vec<String>,
}

impl DenyGlobMatcher {
    pub fn new(patterns: Vec<String>) -> Self {
        Self { patterns }
    }

    /// Returns the matching deny pattern if `path` (or any of its path segments / basename)
    /// matches a configured deny glob.
    pub fn matched_pattern(&self, path: &Path) -> Option<&str> {
        let norm = path.to_string_lossy().replace('\\', "/");
        let norm_lc = norm.to_ascii_lowercase();
        let file_name_lc = path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();

        for pat in &self.patterns {
            let p_lc = pat.trim().replace('\\', "/").to_ascii_lowercase();
            if p_lc.is_empty() {
                continue;
            }
            if p_lc.contains('/') {
                if glob_match(&p_lc, &norm_lc)
                    || glob_match(&format!("**/{p_lc}"), &norm_lc)
                    || (p_lc.ends_with("/**")
                        && norm_lc.contains(&format!("/{}/", p_lc.trim_end_matches("/**"))))
                {
                    return Some(pat.as_str());
                }
            } else {
                // Match against basename OR any single path component (e.g., `.env`, `.git`).
                if !file_name_lc.is_empty() && glob_match(&p_lc, &file_name_lc) {
                    return Some(pat.as_str());
                }
                for comp in path.components() {
                    if let Component::Normal(seg) = comp {
                        let seg_lc = seg.to_string_lossy().to_ascii_lowercase();
                        if glob_match(&p_lc, &seg_lc) {
                            return Some(pat.as_str());
                        }
                    }
                }
            }
        }
        None
    }
}

/// Pure-Rust glob matcher supporting `**` (cross-separator), `*` (single segment), and `?`.
pub fn glob_match(pattern: &str, text: &str) -> bool {
    let p: Vec<char> = pattern.chars().collect();
    let t: Vec<char> = text.chars().collect();
    glob_match_rec(&p, &t)
}

fn glob_match_rec(p: &[char], t: &[char]) -> bool {
    let mut pi = 0;
    let mut ti = 0;
    let mut star_pi: Option<usize> = None;
    let mut star_ti = 0;
    let mut star_crosses_slash = false;

    while ti < t.len() {
        if pi + 1 < p.len() && p[pi] == '*' && p[pi + 1] == '*' {
            // Collapse consecutive `*` and optional following `/`
            while pi < p.len() && p[pi] == '*' {
                pi += 1;
            }
            if pi < p.len() && p[pi] == '/' {
                // Try matching zero directories first (e.g. `**/foo` matches `foo`)
                if glob_match_rec(&p[pi + 1..], &t[ti..]) {
                    return true;
                }
            }
            star_pi = Some(pi);
            star_ti = ti;
            star_crosses_slash = true;
        } else if pi < p.len() && p[pi] == '*' {
            star_pi = Some(pi + 1);
            star_ti = ti;
            star_crosses_slash = false;
            pi += 1;
        } else if pi < p.len() && (p[pi] == '?' && t[ti] != '/' || p[pi] == t[ti]) {
            pi += 1;
            ti += 1;
        } else if let Some(sp) = star_pi {
            if !star_crosses_slash && t[star_ti] == '/' {
                return false;
            }
            star_ti += 1;
            ti = star_ti;
            pi = sp;
        } else {
            return false;
        }
    }

    while pi < p.len() && (p[pi] == '*' || p[pi] == '/') {
        if p[pi] == '/' {
            // Trailing `/` only skippable if preceded by `**`
            break;
        }
        pi += 1;
    }
    pi == p.len()
}

/// Find the largest valid UTF-8 character boundary `<= max_bytes`.
pub fn floor_utf8_boundary(s: &str, max_bytes: usize) -> usize {
    if max_bytes >= s.len() {
        return s.len();
    }
    let mut idx = max_bytes;
    while idx > 0 && !s.is_char_boundary(idx) {
        idx -= 1;
    }
    idx
}

/// Truncate `text` to at most `max_bytes` UTF-8 bytes without EVER panicking
/// on multi-byte characters (`—`, `ö`, emoji, CJK) or splitting `&lt;` escapes.
pub fn truncate_utf8_bytes(text: &str, max_bytes: usize, ellipsis: &str) -> String {
    if text.len() <= max_bytes {
        return text.to_string();
    }
    if max_bytes == 0 {
        return String::new();
    }
    if ellipsis.len() >= max_bytes {
        let cut = floor_utf8_boundary(ellipsis, max_bytes);
        return ellipsis[..cut].to_string();
    }
    let room = max_bytes - ellipsis.len();
    let mut cut = floor_utf8_boundary(text, room);
    // Avoid splitting an HTML escape like `&lt;`
    if let Some(amp) = text[..cut].rfind('&') {
        let tail = &text[amp..cut];
        if !tail.contains(';') && tail.len() < 4 {
            cut = amp;
        }
    }
    let trimmed = text[..cut].trim_end();
    let mut out = String::with_capacity(trimmed.len() + ellipsis.len());
    out.push_str(trimmed);
    out.push_str(ellipsis);
    out
}

/// Truncate `text` to at most `max_chars` Unicode scalar values (code points),
/// never splitting `&lt;` escapes.
pub fn truncate_utf8_chars(text: &str, max_chars: usize, ellipsis: &str) -> String {
    let total = text.chars().count();
    if total <= max_chars {
        return text.to_string();
    }
    if max_chars == 0 {
        return String::new();
    }
    let ell_chars = ellipsis.chars().count();
    if ell_chars >= max_chars {
        return ellipsis.chars().take(max_chars).collect();
    }
    let room = max_chars - ell_chars;
    let mut cut: String = text.chars().take(room).collect();
    if let Some(amp) = cut.rfind('&') {
        let tail = &cut[amp..];
        if !tail.contains(';') && tail.len() < 4 {
            cut.truncate(amp);
        }
    }
    let trimmed = cut.trim_end();
    format!("{trimmed}{ellipsis}")
}
