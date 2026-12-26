use std::ffi::CString;
#[cfg(target_os = "macos")]
use std::ffi::OsStr;
use std::fs::{self, File, OpenOptions, Permissions};
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{fchown, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

/// The bits that make a program run as its owner or group.
const RUNS_AS: u32 = 0o6000;

/// A new file that nobody else may read before it has taken its place.
pub(crate) fn hidden(path: &Path) -> io::Result<File> {
    OpenOptions::new().write(true).create_new(true).mode(0o600).open(path)
}

/// The permissions of an `ordinary` new one.
pub(crate) fn show(file: &File, ordinary: &File) -> io::Result<()> {
    file.set_permissions(ordinary.metadata()?.permissions())
}

pub(crate) fn folder(path: &Path) -> io::Result<File> {
    File::open(path)
}

/// Where an open file or folder really is now.
#[cfg(target_os = "linux")]
pub(crate) fn real(file: &File) -> io::Result<PathBuf> {
    fs::read_link(format!("/proc/self/fd/{}", file.as_raw_fd()))
}

/// A path that leads to this open folder for as long as it is open, whatever happens to its name.
#[cfg(target_os = "linux")]
pub(crate) fn way(folder: &File, _: &Path) -> io::Result<PathBuf> {
    Ok(format!("/proc/self/fd/{}", folder.as_raw_fd()).into())
}

#[cfg(target_os = "macos")]
pub(crate) fn real(file: &File) -> io::Result<PathBuf> {
    let mut name = [0u8; libc::PATH_MAX as usize];
    // Safe: it writes at most that much, with a zero at the end.
    if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETPATH, name.as_mut_ptr()) } == -1 {
        return Err(io::Error::last_os_error());
    }
    let end = name.iter().position(|byte| *byte == 0).unwrap_or(name.len());
    Ok(OsStr::from_bytes(&name[..end]).into())
}

#[cfg(target_os = "macos")]
pub(crate) fn way(folder: &File, _: &Path) -> io::Result<PathBuf> {
    let about = folder.metadata()?;
    Ok(format!("/.vol/{}/{}", about.dev(), about.ino()).into())
}

/// Gives a new file the owner, permissions and notes of an old one. Somebody else's words must not run as the owner, so
/// that right only goes along with `same` words.
pub(crate) fn like(old: &Path, _: &Path, new: &File, same: bool) -> io::Result<()> {
    let (old, about) = (File::open(old)?, fs::metadata(old)?);
    let is = new.metadata()?;
    if (is.uid(), is.gid()) != (about.uid(), about.gid()) {
        fchown(new, Some(about.uid()), Some(about.gid()))
            .map_err(|e| io::Error::new(e.kind(), format!("a new file could not get the same owner and group: {e}")))?;
    }
    notes(&old, new)?;
    // Last, because a new owner takes some permissions away.
    new.set_permissions(Permissions::from_mode(about.mode() & if same { 0o7777 } else { !RUNS_AS & 0o7777 }))
}

/// Two files take each other's place in one step. False: this disk can't, so the first one replaced the second.
pub(crate) fn swap(new: &Path, path: &Path) -> io::Result<bool> {
    match rename(new, path, SWAP) {
        Err(e) if unknown(&e) => fs::rename(new, path).map(|()| false),
        done => done.map(|()| true),
    }
}

/// Fails with `AlreadyExists` when something is there.
pub(crate) fn put(new: &Path, path: &Path) -> io::Result<()> {
    match rename(new, path, ONLY_NEW) {
        Err(e) if unknown(&e) && fs::symlink_metadata(path).is_ok() => Err(io::ErrorKind::AlreadyExists.into()),
        Err(e) if unknown(&e) => fs::rename(new, path),
        done => done,
    }
}

fn unknown(why: &io::Error) -> bool {
    matches!(why.raw_os_error(), Some(libc::ENOTSUP | libc::EINVAL | libc::ENOSYS))
}

#[cfg(target_os = "macos")]
const SWAP: u32 = libc::RENAME_SWAP;
#[cfg(target_os = "macos")]
const ONLY_NEW: u32 = libc::RENAME_EXCL;
#[cfg(target_os = "linux")]
const SWAP: u32 = libc::RENAME_EXCHANGE;
#[cfg(target_os = "linux")]
const ONLY_NEW: u32 = libc::RENAME_NOREPLACE;

fn rename(from: &Path, to: &Path, how: u32) -> io::Result<()> {
    let (from, to) = (CString::new(from.as_os_str().as_bytes())?, CString::new(to.as_os_str().as_bytes())?);
    // Safe, both: the names end in a zero and outlive the call.
    #[cfg(target_os = "macos")]
    let done = unsafe { libc::renamex_np(from.as_ptr(), to.as_ptr(), how) };
    #[cfg(target_os = "linux")]
    let done = unsafe { libc::syscall(libc::SYS_renameat2, libc::AT_FDCWD, from.as_ptr(), libc::AT_FDCWD, to.as_ptr(), how) };
    if done != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Access lists and extended attributes.
#[cfg(target_os = "macos")]
fn notes(old: &File, new: &File) -> io::Result<()> {
    // Safe: both files are open.
    let done = unsafe { libc::fcopyfile(old.as_raw_fd(), new.as_raw_fd(), std::ptr::null_mut(), libc::COPYFILE_ACL | libc::COPYFILE_XATTR) };
    if done < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(target_os = "linux")]
fn notes(old: &File, new: &File) -> io::Result<()> {
    let (old, new) = (old.as_raw_fd(), new.as_raw_fd());
    // Both limits are the kernel's own.
    let (mut names, mut value) = (vec![0u8; 65_536], vec![0u8; 65_536]);
    // Safe, all three: they write at most the size given, and every name ends in a zero.
    let got = unsafe { libc::flistxattr(old, names.as_mut_ptr().cast(), names.len()) };
    for name in names[..got.max(0) as usize].split_inclusive(|byte| *byte == 0) {
        let size = unsafe { libc::fgetxattr(old, name.as_ptr().cast(), value.as_mut_ptr().cast(), value.len()) };
        let done = size < 0 || unsafe { libc::fsetxattr(new, name.as_ptr().cast(), value.as_ptr().cast(), size as usize, 0) } == 0;
        // The access list is who may use the file. The rest is notes, and some of those only the system may write.
        if !done && name.starts_with(b"system.posix_acl_access") {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}
