//! As much of the computer's own SQLite as the lists need.

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::path::Path;
use std::ptr;

#[link(name = "sqlite3")]
extern "C" {
    fn sqlite3_open_v2(name: *const c_char, db: *mut *mut c_void, flags: c_int, vfs: *const c_char) -> c_int;
    fn sqlite3_close(db: *mut c_void) -> c_int;
    fn sqlite3_busy_timeout(db: *mut c_void, ms: c_int) -> c_int;
    fn sqlite3_errmsg(db: *mut c_void) -> *const c_char;
    fn sqlite3_prepare_v2(db: *mut c_void, sql: *const c_char, len: c_int, stmt: *mut *mut c_void, tail: *mut *const c_char) -> c_int;
    fn sqlite3_finalize(stmt: *mut c_void) -> c_int;
    fn sqlite3_step(stmt: *mut c_void) -> c_int;
    fn sqlite3_bind_text(stmt: *mut c_void, at: c_int, text: *const c_char, len: c_int, keep: isize) -> c_int;
    fn sqlite3_column_count(stmt: *mut c_void) -> c_int;
    fn sqlite3_column_text(stmt: *mut c_void, column: c_int) -> *const u8;
    fn sqlite3_column_bytes(stmt: *mut c_void, column: c_int) -> c_int;
}

pub const READ: c_int = 0x1;
pub const WRITE: c_int = 0x2 | 0x4; // read, write and make it when it isn't there
const BUSY_OR_UNREACHABLE: [c_int; 6] = [3, 5, 6, 8, 10, 14];
/// SQLite copies the text before the call returns.
const COPY_IT: isize = -1;

#[derive(Debug)]
pub struct Problem {
    pub words: String,
    /// The file may be fine: it is in use, or cannot be reached just now.
    pub passing: bool,
}

pub struct Db(*mut c_void);

// SAFETY: one connection, used by one thread at a time (`&mut Lists`, or the lock around it).
unsafe impl Send for Db {}

impl Drop for Db {
    fn drop(&mut self) {
        unsafe { sqlite3_close(self.0) };
    }
}

impl Db {
    pub fn open(path: &Path, flags: c_int) -> Result<Db, Problem> {
        let name = CString::new(path.as_os_str().as_encoded_bytes()).map_err(|_| Problem { words: "The path has a zero byte.".into(), passing: true })?;
        let mut raw = ptr::null_mut();
        let code = unsafe { sqlite3_open_v2(name.as_ptr(), &mut raw, flags, ptr::null()) };
        let db = Db(raw);
        if code != 0 {
            return Err(db.problem(code));
        }
        unsafe { sqlite3_busy_timeout(db.0, 5_000) };
        Ok(db)
    }

    fn problem(&self, code: c_int) -> Problem {
        let words = if self.0.is_null() { format!("SQLite {code}") } else { unsafe { CStr::from_ptr(sqlite3_errmsg(self.0)) }.to_string_lossy().into_owned() };
        Problem { words, passing: BUSY_OR_UNREACHABLE.contains(&(code & 0xff)) }
    }

    /// Runs one statement and gives its rows as text.
    pub fn run(&self, sql: &str, values: &[&str]) -> Result<Vec<Vec<String>>, Problem> {
        let mut stmt = ptr::null_mut();
        let code = unsafe { sqlite3_prepare_v2(self.0, sql.as_ptr().cast(), sql.len() as c_int, &mut stmt, ptr::null_mut()) };
        if code != 0 {
            return Err(self.problem(code));
        }
        let mut rows = Vec::new();
        let outcome = (|| {
            for (at, value) in values.iter().enumerate() {
                let code = unsafe { sqlite3_bind_text(stmt, at as c_int + 1, value.as_ptr().cast(), value.len() as c_int, COPY_IT) };
                if code != 0 {
                    return Err(self.problem(code));
                }
            }
            loop {
                match unsafe { sqlite3_step(stmt) } {
                    100 => rows.push((0..unsafe { sqlite3_column_count(stmt) }).map(|column| unsafe { text(stmt, column) }).collect()),
                    101 => return Ok(()),
                    code => return Err(self.problem(code)),
                }
            }
        })();
        unsafe { sqlite3_finalize(stmt) };
        outcome.map(|()| rows)
    }
}

unsafe fn text(stmt: *mut c_void, column: c_int) -> String {
    let at = sqlite3_column_text(stmt, column);
    if at.is_null() {
        return String::new();
    }
    String::from_utf8_lossy(std::slice::from_raw_parts(at, sqlite3_column_bytes(stmt, column).max(0) as usize)).into_owned()
}
