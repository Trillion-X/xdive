//! Sleeping until something changes, and waking whoever sleeps. The word is in the shared memory, so it works between
//! programs, and a reader needs only the right to read it.

use std::sync::atomic::{AtomicU32, Ordering};
use std::time::Duration;

/// Sleeps while `word` is still `seen`, at most `most` long. It may also return early for no reason, so the caller looks
/// again.
pub(crate) fn sleep(word: &AtomicU32, seen: u32, most: Duration) {
    if most.is_zero() || word.load(Ordering::Acquire) != seen {
        return;
    }
    system::sleep(word, seen, most);
}

/// Wakes everybody who sleeps on `word`.
pub(crate) fn ring(word: &AtomicU32) {
    system::ring(word);
}

#[cfg(target_vendor = "apple")]
mod system {
    use std::ffi::{c_char, c_int, c_void};
    use std::sync::atomic::{AtomicU32, AtomicUsize, Ordering};
    use std::time::Duration;

    // From <os/os_sync_wait_on_address.h>, in macOS 14.4 and iOS 17.4 or later.
    type WaitFor = unsafe extern "C" fn(*mut c_void, u64, usize, u32, u32, u64) -> c_int;
    type WakeAll = unsafe extern "C" fn(*mut c_void, usize, u32) -> c_int;
    const SHARED: u32 = 1;
    const MACH_ABSOLUTE_TIME: u32 = 32;

    // What Apple's own C++ library sleeps on in every version before that.
    extern "C" {
        fn __ulock_wait(operation: u32, addr: *mut c_void, value: u64, timeout_us: u32) -> c_int;
        fn __ulock_wake(operation: u32, addr: *mut c_void, wake_value: u64) -> c_int;
    }
    const COMPARE_AND_WAIT_SHARED: u32 = 3;
    const WAKE_ALL: u32 = 0x100;
    const NO_ERRNO: u32 = 0x0100_0000;

    /// Looks a system function up once. 1 means it was looked for and isn't there.
    fn find(kept: &AtomicUsize, name: &'static [u8]) -> Option<usize> {
        let mut at = kept.load(Ordering::Relaxed);
        if at == 0 {
            // SAFETY: `name` ends in a zero byte.
            at = (unsafe { libc::dlsym(libc::RTLD_DEFAULT, name.as_ptr().cast::<c_char>()) } as usize).max(1);
            kept.store(at, Ordering::Relaxed);
        }
        (at > 1).then_some(at)
    }

    pub fn sleep(word: &AtomicU32, seen: u32, most: Duration) {
        static WAIT: AtomicUsize = AtomicUsize::new(0);
        let at = word.as_ptr().cast::<c_void>();
        // SAFETY: the address is a live, aligned word; both calls only read it.
        unsafe {
            if let Some(f) = find(&WAIT, b"os_sync_wait_on_address_with_timeout\0") {
                let f: WaitFor = std::mem::transmute(f);
                f(at, u64::from(seen), 4, SHARED, MACH_ABSOLUTE_TIME, most.as_nanos().clamp(1, u128::from(u64::MAX / 256)) as u64);
            } else {
                let us = most.as_micros().clamp(1, u128::from(u32::MAX - 1)) as u32;
                __ulock_wait(COMPARE_AND_WAIT_SHARED | NO_ERRNO, at, u64::from(seen), us);
            }
        }
    }

    pub fn ring(word: &AtomicU32) {
        static WAKE: AtomicUsize = AtomicUsize::new(0);
        let at = word.as_ptr().cast::<c_void>();
        // SAFETY: the address is a live, aligned word. Nobody sleeping is reported as an error and means nothing.
        unsafe {
            if let Some(f) = find(&WAKE, b"os_sync_wake_by_address_all\0") {
                let f: WakeAll = std::mem::transmute(f);
                f(at, 4, SHARED);
            } else {
                __ulock_wake(COMPARE_AND_WAIT_SHARED | WAKE_ALL | NO_ERRNO, at, 0);
            }
        }
    }
}

#[cfg(any(target_os = "linux", target_os = "android"))]
mod system {
    use std::sync::atomic::AtomicU32;
    use std::time::Duration;

    pub fn sleep(word: &AtomicU32, seen: u32, most: Duration) {
        let t = libc::timespec { tv_sec: most.as_secs().min(i32::MAX as u64) as libc::time_t, tv_nsec: most.subsec_nanos() as _ };
        // SAFETY: the address is a live, aligned word, and waiting needs only the right to read it. No PRIVATE flag: the
        // word is shared between programs.
        unsafe { libc::syscall(libc::SYS_futex, word.as_ptr(), libc::FUTEX_WAIT, seen, &t as *const libc::timespec, 0usize, 0u32) };
    }

    pub fn ring(word: &AtomicU32) {
        // SAFETY: as above.
        unsafe { libc::syscall(libc::SYS_futex, word.as_ptr(), libc::FUTEX_WAKE, i32::MAX, 0usize, 0usize, 0u32) };
    }
}

#[cfg(not(any(target_vendor = "apple", target_os = "linux", target_os = "android")))]
mod system {
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::time::{Duration, Instant};

    /// A system without a way to sleep on memory shared between programs looks once a millisecond.
    pub fn sleep(word: &AtomicU32, seen: u32, most: Duration) {
        let end = Instant::now() + most;
        while word.load(Ordering::Acquire) == seen && Instant::now() < end {
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    pub fn ring(_word: &AtomicU32) {}
}
