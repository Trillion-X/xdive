//! Whether this Mac is at its lock screen, or shows somebody else's login.

#[cfg(target_os = "macos")]
pub(super) fn is_locked() -> bool {
    use std::ffi::{c_char, c_void};
    type Ref = *const c_void;
    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGSessionCopyCurrentDictionary() -> Ref;
    }
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFStringCreateWithCString(allocator: Ref, text: *const c_char, encoding: u32) -> Ref;
        fn CFDictionaryGetValue(dictionary: Ref, key: Ref) -> Ref;
        fn CFGetTypeID(value: Ref) -> usize;
        fn CFBooleanGetTypeID() -> usize;
        fn CFBooleanGetValue(value: Ref) -> u8;
        fn CFRelease(value: Ref);
    }
    const UTF8: u32 = 0x0800_0100;
    // SAFETY: both "Create" and "Copy" hand over one reference each, released below; what "Get" gives lives as long as the dictionary.
    unsafe {
        let session = CGSessionCopyCurrentDictionary();
        if session.is_null() {
            return false;
        }
        let says = |key: &std::ffi::CStr| {
            let key = CFStringCreateWithCString(std::ptr::null(), key.as_ptr(), UTF8);
            if key.is_null() {
                return None;
            }
            let value = CFDictionaryGetValue(session, key);
            CFRelease(key);
            (!value.is_null() && CFGetTypeID(value) == CFBooleanGetTypeID()).then(|| CFBooleanGetValue(value) != 0)
        };
        let locked = says(c"CGSSessionScreenIsLocked") == Some(true) || says(c"kCGSSessionOnConsoleKey") == Some(false);
        CFRelease(session);
        locked
    }
}

#[cfg(not(target_os = "macos"))]
pub(super) fn is_locked() -> bool {
    false
}
