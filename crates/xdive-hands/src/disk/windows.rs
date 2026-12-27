//! Written from Microsoft's pages. Nobody has run it yet.

use std::ffi::OsString;
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::os::windows::fs::OpenOptionsExt;
use std::os::windows::io::AsRawHandle;
use std::path::{Path, PathBuf};
use windows_sys::Win32::Foundation::ERROR_UNABLE_TO_MOVE_REPLACEMENT_2;
use windows_sys::Win32::Security::{
    GetFileSecurityW, SetFileSecurityW, DACL_SECURITY_INFORMATION, GROUP_SECURITY_INFORMATION, OWNER_SECURITY_INFORMATION,
};
use windows_sys::Win32::Storage::FileSystem::{GetFinalPathNameByHandleW, MoveFileExW, ReplaceFileW, FILE_FLAG_BACKUP_SEMANTICS};

/// A new file gets what its folder gives, from the start.
pub(crate) fn hidden(path: &Path) -> io::Result<File> {
    File::create_new(path)
}

pub(crate) fn show(_: &File, _: &File) -> io::Result<()> {
    Ok(())
}

pub(crate) fn folder(path: &Path) -> io::Result<File> {
    OpenOptions::new().read(true).custom_flags(FILE_FLAG_BACKUP_SEMANTICS).open(path)
}

/// Where an open file or folder really is now, in the long form that `canonicalize` gives too.
pub(crate) fn real(file: &File) -> io::Result<PathBuf> {
    // The longest name Windows knows.
    let mut name = vec![0u16; 32_768];
    // Safe: it writes at most that much and says how much.
    let got = unsafe { GetFinalPathNameByHandleW(file.as_raw_handle() as _, name.as_mut_ptr(), name.len() as u32, 0) } as usize;
    if got == 0 || got > name.len() {
        return Err(io::Error::last_os_error());
    }
    Ok(OsString::from_wide(&name[..got]).into())
}

/// Windows has no name for an open folder that would stay.
pub(crate) fn way(_: &File, path: &Path) -> io::Result<PathBuf> {
    Ok(path.into())
}

fn wide(path: &Path) -> Vec<u16> {
    path.as_os_str().encode_wide().chain([0]).collect()
}

fn check(worked: i32) -> io::Result<()> {
    if worked == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Who owns it and who may use it. `ReplaceFileW` keeps the second and not the first.
/// Per `README.md`, if the original owner cannot be preserved, nothing is changed and the error is returned.
pub(crate) fn like(old: &Path, new: &Path, _: &File, _: bool) -> io::Result<()> {
    let what = OWNER_SECURITY_INFORMATION | GROUP_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION;
    let (old, new) = (wide(old), wide(new));
    let mut size = 0;
    // Safe, all three: the names end in a zero, and it writes at most the size given. The first call only asks for that.
    unsafe { GetFileSecurityW(old.as_ptr(), what, std::ptr::null_mut(), 0, &mut size) };
    if size == 0 {
        return Err(io::Error::last_os_error());
    }
    // Eight bytes each, because what is written holds pointers.
    let mut about = vec![0u64; (size as usize).div_ceil(8)];
    check(unsafe { GetFileSecurityW(old.as_ptr(), what, about.as_mut_ptr().cast(), size, &mut size) })?;
    check(unsafe { SetFileSecurityW(new.as_ptr(), what, about.as_mut_ptr().cast()) })
        .map_err(|e| io::Error::new(e.kind(), format!("a new file could not get the same owner and permissions: {e}")))
}

/// The old one goes aside under a name of its own, so that no failure can lose it, and then takes the new one's name.
/// Once `ReplaceFileW` succeeds, `path` is already replaced: never return `Err` afterward (which would mislead the caller
/// and discard the undo record). Return `Ok(false)` if moving `aside` back to `new` fails after a retry.
pub(crate) fn swap(new: &Path, path: &Path) -> io::Result<bool> {
    let mut aside = new.as_os_str().to_owned();
    aside.push("-old");
    let aside = PathBuf::from(aside);
    let (from, to, old) = (wide(new), wide(path), wide(&aside));
    // Safe: the names end in a zero and outlive the call.
    let done = check(unsafe { ReplaceFileW(to.as_ptr(), from.as_ptr(), old.as_ptr(), 0, std::ptr::null(), std::ptr::null()) });
    if let Err(e) = done {
        // Only this one error leaves the old file under the other name. After every other, both are where they were.
        if e.raw_os_error() == Some(ERROR_UNABLE_TO_MOVE_REPLACEMENT_2 as i32) {
            fs::rename(&aside, path).map_err(|e| io::Error::new(e.kind(), format!("the old file is now {}: {e}", aside.display())))?;
        }
        return Err(e);
    }
    if fs::rename(&aside, new).is_ok() {
        return Ok(true);
    }
    // Brief retry in case antivirus or the search indexer momentarily opened the backup file.
    std::thread::sleep(std::time::Duration::from_millis(20));
    if fs::rename(&aside, new).is_ok() {
        return Ok(true);
    }
    let _ = fs::remove_file(&aside);
    Ok(false)
}

/// Fails with `AlreadyExists` when something is there.
pub(crate) fn put(new: &Path, path: &Path) -> io::Result<()> {
    let (from, to) = (wide(new), wide(path));
    // Safe: both names end in a zero and outlive the call.
    check(unsafe { MoveFileExW(from.as_ptr(), to.as_ptr(), 0) })
}
