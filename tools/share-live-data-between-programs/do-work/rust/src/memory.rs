//! Memory two programs can look at. It never has a name anybody else could open, never becomes a file, and is gone when
//! the last program lets go of it.

use std::io;
use std::os::fd::{AsRawFd, BorrowedFd, FromRawFd, OwnedFd};
use std::ptr::NonNull;

/// New shared memory: one handle that may write and one that may only read. The second is the one to give away: the
/// system itself refuses to let its holder write.
pub(crate) struct New {
    pub write: OwnedFd,
    pub read_only: OwnedFd,
}

fn last() -> io::Error {
    io::Error::last_os_error()
}

fn kept_from_children(fd: OwnedFd) -> io::Result<OwnedFd> {
    // SAFETY: the descriptor is ours and open.
    let set = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC) };
    if set < 0 { Err(last()) } else { Ok(fd) }
}

fn set_length(fd: &OwnedFd, bytes: usize) -> io::Result<()> {
    let n = libc::off_t::try_from(bytes).map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
    // SAFETY: the descriptor is ours and open.
    if unsafe { libc::ftruncate(fd.as_raw_fd(), n) } < 0 { Err(last()) } else { Ok(()) }
}

#[cfg(target_vendor = "apple")]
pub(crate) fn new(bytes: usize) -> io::Result<New> {
    use std::ffi::CString;
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::{SystemTime, UNIX_EPOCH};
    static COUNT: AtomicU64 = AtomicU64::new(0);

    // Apple's systems make shared memory only by name. The name lives for the few microseconds between these calls,
    // can't already exist (O_EXCL), and opens only for the same person (0600).
    for _ in 0..16 {
        let t = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_nanos() as u64);
        let mixed = (t ^ COUNT.fetch_add(1, Ordering::Relaxed).rotate_left(40) ^ (u64::from(std::process::id()) << 20)).wrapping_mul(0x9E37_79B9_7F4A_7C15);
        let name = CString::new(format!("/live-{mixed:016x}")).expect("no zero byte in the name");
        // SAFETY: `name` is a C string; the descriptors are checked before they are owned.
        unsafe {
            let w = libc::shm_open(name.as_ptr(), libc::O_RDWR | libc::O_CREAT | libc::O_EXCL, 0o600 as libc::c_uint);
            if w < 0 {
                let e = last();
                if e.kind() == io::ErrorKind::AlreadyExists {
                    continue;
                }
                return Err(e);
            }
            let write = OwnedFd::from_raw_fd(w);
            let r = libc::shm_open(name.as_ptr(), libc::O_RDONLY, 0 as libc::c_uint);
            let opened = last();
            libc::shm_unlink(name.as_ptr());
            if r < 0 {
                return Err(opened);
            }
            let read_only = OwnedFd::from_raw_fd(r);
            // Its length can be set only once here, so nobody can cut it short under a reader.
            set_length(&write, bytes)?;
            return Ok(New { write: kept_from_children(write)?, read_only: kept_from_children(read_only)? });
        }
    }
    Err(io::Error::from(io::ErrorKind::AlreadyExists))
}

#[cfg(any(target_os = "linux", target_os = "android"))]
pub(crate) fn new(bytes: usize) -> io::Result<New> {
    use std::fs::OpenOptions;
    // SAFETY: the name is a C string; the descriptor is checked before it is owned.
    let write = unsafe {
        let fd = libc::memfd_create(c"live".as_ptr(), libc::MFD_CLOEXEC | libc::MFD_ALLOW_SEALING);
        if fd < 0 {
            return Err(last());
        }
        OwnedFd::from_raw_fd(fd)
    };
    set_length(&write, bytes)?;
    // Nobody can cut it short under a reader, or take that promise back.
    // SAFETY: the descriptor is ours and open.
    if unsafe { libc::fcntl(write.as_raw_fd(), libc::F_ADD_SEALS, libc::F_SEAL_SHRINK | libc::F_SEAL_GROW | libc::F_SEAL_SEAL) } < 0 {
        return Err(last());
    }
    let read_only = OpenOptions::new().read(true).open(format!("/proc/self/fd/{}", write.as_raw_fd()))?;
    Ok(New { write, read_only: kept_from_children(read_only.into())? })
}

/// A view of shared memory, held until dropped.
pub(crate) struct Map {
    at: NonNull<u8>,
    bytes: usize,
}

// SAFETY: it is only an address and a length. What is read and written there is ordered by the writer and the reader.
unsafe impl Send for Map {}
unsafe impl Sync for Map {}

impl Map {
    pub fn new(fd: BorrowedFd<'_>, bytes: usize, may_write: bool) -> io::Result<Map> {
        let rights = if may_write { libc::PROT_READ | libc::PROT_WRITE } else { libc::PROT_READ };
        // SAFETY: a new mapping at an address the system chooses.
        let at = unsafe { libc::mmap(std::ptr::null_mut(), bytes, rights, libc::MAP_SHARED, fd.as_raw_fd(), 0) };
        if at == libc::MAP_FAILED {
            return Err(last());
        }
        Ok(Map { at: NonNull::new(at.cast()).ok_or_else(last)?, bytes })
    }

    /// The address `offset` bytes in, for `len` bytes. Stops the program if that isn't inside.
    #[inline]
    pub fn at(&self, offset: usize, len: usize) -> *mut u8 {
        assert!(offset.checked_add(len).is_some_and(|end| end <= self.bytes), "outside the shared memory");
        // SAFETY: just checked.
        unsafe { self.at.as_ptr().add(offset) }
    }
}

impl Drop for Map {
    fn drop(&mut self) {
        // SAFETY: the mapping is ours and nothing borrowed from it can outlive it.
        unsafe { libc::munmap(self.at.as_ptr().cast(), self.bytes) };
    }
}

/// How many bytes the shared memory behind a handle holds.
pub(crate) fn length(fd: BorrowedFd<'_>) -> io::Result<usize> {
    // SAFETY: an all-zero stat is valid, and the call only fills it in.
    unsafe {
        let mut s: libc::stat = std::mem::zeroed();
        if libc::fstat(fd.as_raw_fd(), &mut s) < 0 {
            return Err(last());
        }
        usize::try_from(s.st_size).map_err(|_| io::Error::from(io::ErrorKind::InvalidData))
    }
}
