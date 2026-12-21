//! Parent-directory OS watcher (native macOS/BSD `kqueue` `EVFILT_VNODE`)
//! surviving atomic-rename editors with a 25 ms rename-settle retry.
//!
//! Sets an `AtomicBool` dirty flag instead of blocking turn assembly.

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::Duration;

/// Default rename-settle window matching CSSOT Section 3 (25 ms).
pub const DEFAULT_RENAME_SETTLE_MS: u64 = 25;

/// Lightweight parent-directory watcher that flags cache dirtiness on OS vnode events.
pub struct ParentDirWatcher {
    dirty: Arc<AtomicBool>,
    event_count: Arc<AtomicU64>,
    stop: Arc<AtomicBool>,
    watched_dirs: Vec<PathBuf>,
    handle: Option<JoinHandle<()>>,
}

impl ParentDirWatcher {
    /// Start watching `parent_dirs` in a background thread.
    /// Watching parent directories guarantees atomic-rename editors (`temp -> rename`)
    /// fire `NOTE_WRITE` even when the target file's inode changes!
    pub fn start(parent_dirs: Vec<PathBuf>, settle_ms: u64) -> Self {
        let dirty = Arc::new(AtomicBool::new(false));
        let event_count = Arc::new(AtomicU64::new(0));
        let stop = Arc::new(AtomicBool::new(false));

        let dirs_clone = parent_dirs.clone();
        let dirty_c = Arc::clone(&dirty);
        let events_c = Arc::clone(&event_count);
        let stop_c = Arc::clone(&stop);
        let settle = Duration::from_millis(settle_ms.max(1));

        let handle = if dirs_clone.is_empty() {
            None
        } else {
            thread::Builder::new()
                .name("context-parent-watcher".to_string())
                .spawn(move || {
                    watch_loop(dirs_clone, dirty_c, events_c, stop_c, settle);
                })
                .ok()
        };

        Self {
            dirty,
            event_count,
            stop,
            watched_dirs: parent_dirs,
            handle,
        }
    }

    pub fn dirty_flag(&self) -> Arc<AtomicBool> {
        Arc::clone(&self.dirty)
    }

    pub fn is_dirty(&self) -> bool {
        self.dirty.load(Ordering::Acquire)
    }

    pub fn take_dirty(&self) -> bool {
        self.dirty.swap(false, Ordering::AcqRel)
    }

    pub fn mark_dirty(&self) {
        self.dirty.store(true, Ordering::Release);
    }

    pub fn event_count(&self) -> u64 {
        self.event_count.load(Ordering::Acquire)
    }

    pub fn watched_dirs(&self) -> &[PathBuf] {
        &self.watched_dirs
    }
}

impl Drop for ParentDirWatcher {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

#[cfg(any(
    target_os = "macos",
    target_os = "freebsd",
    target_os = "openbsd",
    target_os = "netbsd",
    target_os = "dragonfly"
))]
fn watch_loop(
    dirs: Vec<PathBuf>,
    dirty: Arc<AtomicBool>,
    event_count: Arc<AtomicU64>,
    stop: Arc<AtomicBool>,
    settle: Duration,
) {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;

    let kq = unsafe { libc::kqueue() };
    if kq < 0 {
        return;
    }

    let mut fds: Vec<libc::c_int> = Vec::new();
    for dir in &dirs {
        let Ok(cpath) = CString::new(dir.as_os_str().as_bytes()) else {
            continue;
        };
        let fd = unsafe { libc::open(cpath.as_ptr(), libc::O_EVTONLY | libc::O_CLOEXEC) };
        if fd >= 0 {
            fds.push(fd);
            let ev = libc::kevent {
                ident: fd as libc::uintptr_t,
                filter: libc::EVFILT_VNODE,
                flags: libc::EV_ADD | libc::EV_CLEAR,
                fflags: libc::NOTE_WRITE
                    | libc::NOTE_RENAME
                    | libc::NOTE_DELETE
                    | libc::NOTE_EXTEND
                    | libc::NOTE_ATTRIB,
                data: 0,
                udata: std::ptr::null_mut(),
            };
            unsafe {
                libc::kevent(kq, &ev, 1, std::ptr::null_mut(), 0, std::ptr::null());
            }
        }
    }

    let mut events = [libc::kevent {
        ident: 0,
        filter: 0,
        flags: 0,
        fflags: 0,
        data: 0,
        udata: std::ptr::null_mut(),
    }; 16];

    let timeout = libc::timespec {
        tv_sec: 0,
        tv_nsec: 100_000_000, // 100 ms poll wake for clean Drop shutdown
    };

    while !stop.load(Ordering::Acquire) {
        let n = unsafe {
            libc::kevent(
                kq,
                std::ptr::null(),
                0,
                events.as_mut_ptr(),
                events.len() as libc::c_int,
                &timeout,
            )
        };
        if n > 0 {
            // Brief rename-settle window so temp-write + rename finishes before reader stats.
            thread::sleep(settle);
            event_count.fetch_add(n as u64, Ordering::AcqRel);
            dirty.store(true, Ordering::Release);
        } else if n < 0 {
            let err = std::io::Error::last_os_error();
            if err.kind() != std::io::ErrorKind::Interrupted {
                break;
            }
        }
    }

    for fd in fds {
        unsafe {
            libc::close(fd);
        }
    }
    unsafe {
        libc::close(kq);
    }
}

#[cfg(not(any(
    target_os = "macos",
    target_os = "freebsd",
    target_os = "openbsd",
    target_os = "netbsd",
    target_os = "dragonfly"
)))]
fn watch_loop(
    _dirs: Vec<PathBuf>,
    _dirty: Arc<AtomicBool>,
    _event_count: Arc<AtomicU64>,
    stop: Arc<AtomicBool>,
    _settle: Duration,
) {
    while !stop.load(Ordering::Acquire) {
        thread::sleep(Duration::from_millis(100));
    }
}
