//! Windows low-level stop-key hook (`WH_KEYBOARD_LL`) for C13.
//!
//! Uses Windows' own `LLKHF_INJECTED` (0x10) and `LLKHF_LOWER_IL_INJECTED` (0x02) flags so
//! injected keys from Cua (`SendInput`) or any guest program NEVER count as the owner's
//! Escape-twice stop key.

pub const WM_KEYDOWN: u32 = 0x0100;
pub const WM_SYSKEYDOWN: u32 = 0x0104;
pub const VK_ESCAPE: u32 = 0x1B;
pub const LLKHF_LOWER_IL_INJECTED: u32 = 0x0000_0002;
pub const LLKHF_INJECTED: u32 = 0x0000_0010;
pub const DOUBLE_ESC_WINDOW_S: f64 = 1.0;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HookAction {
    Ignore,
    IgnoreInjected,
    FirstEscape,
    StopEveryone,
}

#[derive(Debug, Default)]
pub struct StopKeyArbiter {
    last_escape_s: Option<f64>,
    pub injected_escapes_seen: u64,
    pub physical_stops: u64,
}

impl StopKeyArbiter {
    pub fn observe(&mut self, wparam: u32, vk: u32, flags: u32, now_s: f64) -> HookAction {
        if wparam != WM_KEYDOWN && wparam != WM_SYSKEYDOWN {
            return HookAction::Ignore;
        }
        if vk != VK_ESCAPE {
            return HookAction::Ignore;
        }
        if flags & (LLKHF_INJECTED | LLKHF_LOWER_IL_INJECTED) != 0 {
            self.injected_escapes_seen += 1;
            return HookAction::IgnoreInjected;
        }
        if let Some(prev) = self.last_escape_s {
            if now_s >= prev && (now_s - prev) <= DOUBLE_ESC_WINDOW_S {
                self.last_escape_s = None;
                self.physical_stops += 1;
                return HookAction::StopEveryone;
            }
        }
        self.last_escape_s = Some(now_s);
        HookAction::FirstEscape
    }

    pub fn on_hook_lost(&mut self) -> HookAction {
        self.physical_stops += 1;
        HookAction::StopEveryone
    }
}

#[cfg(windows)]
pub mod live {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
    use std::sync::mpsc::channel;
    use std::sync::{Mutex, OnceLock};
    use std::time::{Duration, Instant};
    use windows_sys::Win32::Foundation::{LPARAM, LRESULT, WPARAM};
    use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows_sys::Win32::System::Threading::GetCurrentThreadId;
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        CallNextHookEx, DispatchMessageW, GetMessageW, PostThreadMessageW, SetWindowsHookExW, TranslateMessage,
        UnhookWindowsHookEx, HC_ACTION, KBDLLHOOKSTRUCT, MSG, WH_KEYBOARD_LL, WM_QUIT,
    };
    use xdive_hands::StopEveryone;

    struct State {
        arbiter: StopKeyArbiter,
        stopper: Option<StopEveryone>,
        clock: Instant,
    }

    static STATE: OnceLock<Mutex<State>> = OnceLock::new();
    static INJECTED_ESCAPES: AtomicU64 = AtomicU64::new(0);
    static PHYSICAL_STOPS: AtomicU64 = AtomicU64::new(0);

    unsafe extern "system" fn kb_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
        if code == HC_ACTION as i32 {
            let k = unsafe { &*(lparam as *const KBDLLHOOKSTRUCT) };
            if let Some(state) = STATE.get() {
                let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
                let t = guard.clock.elapsed().as_secs_f64();
                match guard.arbiter.observe(wparam as u32, k.vkCode, k.flags, t) {
                    HookAction::IgnoreInjected => {
                        INJECTED_ESCAPES.fetch_add(1, SeqCst);
                    }
                    HookAction::StopEveryone => {
                        PHYSICAL_STOPS.fetch_add(1, SeqCst);
                        if let Some(stopper) = &guard.stopper {
                            stopper.now();
                        }
                    }
                    _ => {}
                }
            }
        }
        unsafe { CallNextHookEx(std::ptr::null_mut(), code, wparam, lparam) }
    }

    pub struct StopHook {
        thread_id: u32,
    }

    impl StopHook {
        pub fn start(stopper: StopEveryone) -> Result<Self, String> {
            INJECTED_ESCAPES.store(0, SeqCst);
            PHYSICAL_STOPS.store(0, SeqCst);
            let cell = STATE.get_or_init(|| {
                Mutex::new(State {
                    arbiter: StopKeyArbiter::default(),
                    stopper: None,
                    clock: Instant::now(),
                })
            });
            {
                let mut g = cell.lock().unwrap_or_else(|e| e.into_inner());
                g.arbiter = StopKeyArbiter::default();
                g.stopper = Some(stopper);
                g.clock = Instant::now();
            }
            let (tx, rx) = channel::<Result<u32, String>>();
            std::thread::Builder::new()
                .name("xdive-win-stop-hook".into())
                .spawn(move || unsafe {
                    let module = GetModuleHandleW(std::ptr::null());
                    let hook = SetWindowsHookExW(WH_KEYBOARD_LL, Some(kb_proc), module, 0);
                    if hook.is_null() {
                        let _ = tx.send(Err(format!("SetWindowsHookExW failed: {}", std::io::Error::last_os_error())));
                        return;
                    }
                    let _ = tx.send(Ok(GetCurrentThreadId()));
                    let mut msg: MSG = std::mem::zeroed();
                    loop {
                        let got = GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0);
                        if got == 0 {
                            break;
                        }
                        if got == -1 {
                            PHYSICAL_STOPS.fetch_add(1, SeqCst);
                            if let Some(cell) = STATE.get() {
                                let g = cell.lock().unwrap_or_else(|e| e.into_inner());
                                if let Some(s) = &g.stopper {
                                    s.now();
                                }
                            }
                            break;
                        }
                        TranslateMessage(&msg);
                        DispatchMessageW(&msg);
                    }
                    UnhookWindowsHookEx(hook);
                })
                .map_err(|e| e.to_string())?;
            let thread_id = rx
                .recv_timeout(Duration::from_secs(5))
                .map_err(|_| "hook thread timed out".to_string())??;
            Ok(Self { thread_id })
        }

        pub fn injected_escapes(&self) -> u64 {
            INJECTED_ESCAPES.load(SeqCst)
        }

        pub fn physical_stops(&self) -> u64 {
            PHYSICAL_STOPS.load(SeqCst)
        }
    }

    impl Drop for StopHook {
        fn drop(&mut self) {
            if let Some(cell) = STATE.get() {
                let mut g = cell.lock().unwrap_or_else(|e| e.into_inner());
                g.stopper = None;
            }
            unsafe {
                PostThreadMessageW(self.thread_id, WM_QUIT, 0, 0);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn injected_escape_twice_never_stops_owner_while_physical_escape_twice_does() {
        let mut a = StopKeyArbiter::default();
        // Injected by Cua / SendInput (LLKHF_INJECTED)
        assert_eq!(a.observe(WM_KEYDOWN, VK_ESCAPE, LLKHF_INJECTED, 0.1), HookAction::IgnoreInjected);
        assert_eq!(a.observe(WM_KEYDOWN, VK_ESCAPE, LLKHF_INJECTED, 0.2), HookAction::IgnoreInjected);
        // Lower-IL injected
        assert_eq!(a.observe(WM_KEYDOWN, VK_ESCAPE, LLKHF_LOWER_IL_INJECTED, 0.3), HookAction::IgnoreInjected);
        assert_eq!(a.physical_stops, 0);
        assert_eq!(a.injected_escapes_seen, 3);

        // Physical Escape twice within 1.0s triggers stop
        assert_eq!(a.observe(WM_KEYDOWN, VK_ESCAPE, 0, 1.0), HookAction::FirstEscape);
        assert_eq!(a.observe(WM_KEYDOWN, VK_ESCAPE, 0, 1.4), HookAction::StopEveryone);
        assert_eq!(a.physical_stops, 1);

        // Escape presses too far apart do not trigger stop
        assert_eq!(a.observe(WM_KEYDOWN, VK_ESCAPE, 0, 5.0), HookAction::FirstEscape);
        assert_eq!(a.observe(WM_KEYDOWN, VK_ESCAPE, 0, 6.5), HookAction::FirstEscape);
        assert_eq!(a.physical_stops, 1);

        // Hook failure fails safe
        assert_eq!(a.on_hook_lost(), HookAction::StopEveryone);
        assert_eq!(a.physical_stops, 2);
    }
}
