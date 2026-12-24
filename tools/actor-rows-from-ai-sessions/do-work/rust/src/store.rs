//! Asks one read-only question of another program's SQLite file. Never writes, never waits long, never makes a file.
//! It uses the SQLite the computer already has, so the library that ships stays small.

use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::fs::File;
use std::io::Read;
use std::os::raw::{c_char, c_int, c_void};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::{Mutex, OnceLock};

const OK: c_int = 0;
const ROW: c_int = 100;
const DONE: c_int = 101;
const OPEN_READ_ONLY: c_int = 0x1;
const OPEN_URI: c_int = 0x40;
const OPEN_NO_MUTEX: c_int = 0x8000;
const NULL_VALUE: c_int = 5;

#[link(name = "sqlite3")]
extern "C" {
    fn sqlite3_open_v2(file: *const c_char, db: *mut *mut c_void, flags: c_int, vfs: *const c_char) -> c_int;
    fn sqlite3_close(db: *mut c_void) -> c_int;
    fn sqlite3_busy_timeout(db: *mut c_void, ms: c_int) -> c_int;
    fn sqlite3_errmsg(db: *mut c_void) -> *const c_char;
    fn sqlite3_prepare_v2(db: *mut c_void, sql: *const c_char, len: c_int, stmt: *mut *mut c_void, tail: *mut *const c_char) -> c_int;
    fn sqlite3_bind_parameter_index(stmt: *mut c_void, name: *const c_char) -> c_int;
    fn sqlite3_bind_text(stmt: *mut c_void, at: c_int, text: *const c_char, len: c_int, free: *const c_void) -> c_int;
    fn sqlite3_step(stmt: *mut c_void) -> c_int;
    fn sqlite3_finalize(stmt: *mut c_void) -> c_int;
    fn sqlite3_column_count(stmt: *mut c_void) -> c_int;
    fn sqlite3_column_name(stmt: *mut c_void, at: c_int) -> *const c_char;
    fn sqlite3_column_type(stmt: *mut c_void, at: c_int) -> c_int;
    fn sqlite3_column_text(stmt: *mut c_void, at: c_int) -> *const u8;
    fn sqlite3_column_bytes(stmt: *mut c_void, at: c_int) -> c_int;
}

struct Db(*mut c_void);

// One thread at a time uses it: it is only ever taken out of `OPEN`, used, and put back.
unsafe impl Send for Db {}

impl Drop for Db {
    fn drop(&mut self) {
        unsafe { sqlite3_close(self.0) };
    }
}

struct Question(*mut c_void);

impl Drop for Question {
    fn drop(&mut self) {
        unsafe { sqlite3_finalize(self.0) };
    }
}

/// The file as an address, and whether it may stay open. A store that keeps its changes in a `-wal` file has none once its
/// program closed it, and a read-only open cannot make one: it is read as it stands. Every other store is read with its
/// program's locks, so never half-written.
fn address(file: &Path) -> (String, bool) {
    let mut uri = String::from("file:");
    for byte in file.to_string_lossy().bytes() {
        match byte {
            b'/' | b'-' | b'_' | b'.' | b'~' => uri.push(byte as char),
            b if b.is_ascii_alphanumeric() => uri.push(b as char),
            b => uri.push_str(&format!("%{b:02X}")),
        }
    }
    let mut side = file.as_os_str().to_owned();
    side.push("-wal");
    let live = Path::new(&side).exists() || !uses_wal(file);
    if !live {
        uri.push_str("?immutable=1");
    }
    (uri, live)
}

/// The file's 19th byte says how changes are written to it: 2 is with a `-wal` file.
fn uses_wal(file: &Path) -> bool {
    let mut head = [0; 19];
    File::open(file).and_then(|mut file| file.read_exact(&mut head)).is_ok() && head[18] == 2
}

/// Opening a store costs more than asking it, so a live one stays open between questions (nothing is held while it waits).
/// The file's own number is kept with it: a store that was replaced is opened again.
fn open_stores() -> &'static Mutex<HashMap<PathBuf, (u64, Db)>> {
    static OPEN: OnceLock<Mutex<HashMap<PathBuf, (u64, Db)>>> = OnceLock::new();
    OPEN.get_or_init(Default::default)
}

fn open(file: &Path) -> Result<(Db, bool), String> {
    let (uri, live) = address(file);
    let uri = CString::new(uri).map_err(|_| "the file's name holds a nul".to_string())?;
    let mut raw: *mut c_void = ptr::null_mut();
    let code = unsafe { sqlite3_open_v2(uri.as_ptr(), &mut raw, OPEN_READ_ONLY | OPEN_URI | OPEN_NO_MUTEX, ptr::null()) };
    let db = Db(raw);
    if code != OK || raw.is_null() {
        return Err(format!("the store does not open ({code})"));
    }
    unsafe { sqlite3_busy_timeout(db.0, 50) };
    Ok((db, live))
}

/// The rows of one question. A column that is empty in the store is not in its row. `values` fill the named places (`:since`).
pub fn ask(file: &Path, sql: &str, values: &[(&str, &str)]) -> Result<Vec<HashMap<String, String>>, String> {
    let sql = CString::new(sql).map_err(|_| "the question holds a nul".to_string())?;
    let number = file.metadata().map_err(|e| e.to_string())?.ino();
    let kept = open_stores().lock().ok().and_then(|mut all| all.remove(file)).filter(|(n, _)| *n == number);
    let (db, live) = match kept {
        Some((_, db)) => (db, true),
        None => open(file)?,
    };
    let rows = ask_open(&db, &sql, values)?;
    if live {
        if let Ok(mut all) = open_stores().lock() {
            all.insert(file.to_path_buf(), (number, db));
        }
    }
    Ok(rows)
}

fn ask_open(db: &Db, sql: &CStr, values: &[(&str, &str)]) -> Result<Vec<HashMap<String, String>>, String> {
    unsafe {
        let said = |db: &Db| CStr::from_ptr(sqlite3_errmsg(db.0)).to_string_lossy().into_owned();

        let mut stmt: *mut c_void = ptr::null_mut();
        if sqlite3_prepare_v2(db.0, sql.as_ptr(), -1, &mut stmt, ptr::null_mut()) != OK || stmt.is_null() {
            return Err(said(db));
        }
        let question = Question(stmt);
        let mut kept = Vec::with_capacity(values.len());
        for (name, value) in values {
            let (Ok(name), Ok(value)) = (CString::new(*name), CString::new(*value)) else { continue };
            let at = sqlite3_bind_parameter_index(question.0, name.as_ptr());
            if at > 0 {
                sqlite3_bind_text(question.0, at, value.as_ptr(), -1, ptr::null());
                kept.push(value); // SQLite reads it in place, so it must outlive the question
            }
        }
        let names: Vec<String> = (0..sqlite3_column_count(question.0))
            .map(|c| CStr::from_ptr(sqlite3_column_name(question.0, c)).to_string_lossy().into_owned())
            .collect();
        let mut rows = Vec::new();
        loop {
            match sqlite3_step(question.0) {
                ROW => {
                    let mut row = HashMap::with_capacity(names.len());
                    for (c, name) in names.iter().enumerate() {
                        let c = c as c_int;
                        if sqlite3_column_type(question.0, c) == NULL_VALUE {
                            continue;
                        }
                        let text = sqlite3_column_text(question.0, c);
                        let len = sqlite3_column_bytes(question.0, c).max(0) as usize;
                        if !text.is_null() {
                            let bytes = std::slice::from_raw_parts(text, len);
                            row.insert(name.clone(), String::from_utf8_lossy(bytes).into_owned());
                        }
                    }
                    rows.push(row);
                }
                DONE => break,
                _ => return Err(said(db)),
            }
        }
        drop(question);
        drop(kept);
        Ok(rows)
    }
}

#[cfg(test)]
pub fn make(file: &Path, sql: &str) {
    write(file, sql);
}

#[cfg(test)]
fn write(file: &Path, sql: &str) -> Db {
    #[link(name = "sqlite3")]
    extern "C" {
        fn sqlite3_exec(db: *mut c_void, sql: *const c_char, each: *const c_void, arg: *mut c_void, err: *mut *mut c_char) -> c_int;
    }
    let (file, sql) = (CString::new(file.to_string_lossy().as_bytes()).unwrap(), CString::new(sql).unwrap());
    unsafe {
        let mut raw: *mut c_void = ptr::null_mut();
        assert_eq!(sqlite3_open_v2(file.as_ptr(), &mut raw, 0x2 | 0x4, ptr::null()), OK);
        let db = Db(raw);
        assert_eq!(sqlite3_exec(db.0, sql.as_ptr(), ptr::null(), ptr::null_mut(), ptr::null_mut()), OK);
        db
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_store_is_never_read_half_written() {
        let home = tempfile::tempdir().unwrap();
        let says = |file: &Path| ask(file, "select a from t", &[]).map(|rows| rows.iter().map(|r| r["a"].clone()).collect::<Vec<_>>());
        for mode in ["delete", "wal"] {
            let file = home.path().join(mode);
            make(&file, &format!("pragma journal_mode = {mode}; create table t(a); insert into t values('one');"));
            assert_eq!(says(&file).unwrap(), ["one"], "{mode}, closed");
            let writer = write(&file, "begin exclusive; update t set a = 'half';");
            match mode {
                "wal" => assert_eq!(says(&file).unwrap(), ["one"], "what was there before"),
                _ => assert!(says(&file).unwrap_err().contains("locked")),
            }
            drop(writer);
            assert_eq!(says(&file).unwrap(), ["one"], "{mode}, taken back");
            make(&file, "update t set a = 'two'");
            assert_eq!(says(&file).unwrap(), ["two"], "{mode}, written");
        }
    }
}
