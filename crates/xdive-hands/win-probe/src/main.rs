//! Single-run Windows verification probe (`xdive-win-probe.exe`).
//!
//! Answers every Windows assumption from `ASSUMPTIONS.md` in one run, writes `probe-report.json`,
//! and leaves zero leftover processes, registry keys, or files.

mod stop_hook;

#[cfg(not(windows))]
fn main() {
    eprintln!("xdive-win-probe runs on Windows only.");
    std::process::exit(1);
}

#[cfg(windows)]
fn main() {
    win::run();
}

#[cfg(windows)]
mod win {
    use crate::stop_hook::live::StopHook;
    use serde_json::{json, Value};
    use std::collections::hash_map::DefaultHasher;
    use std::collections::BTreeMap;
    use std::ffi::OsString;
    use std::fs;
    use std::hash::{Hash, Hasher};
    use std::mem::size_of;
    use std::path::PathBuf;
    use std::process::Command;
    use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
    use std::sync::Arc;
    use std::time::{Duration, Instant};
    use windows_sys::core::BOOL;
    use windows_sys::Win32::Foundation::{CloseHandle, HWND, LPARAM, POINT, RECT};
    use windows_sys::Win32::Graphics::Gdi::{EnumDisplayMonitors, GetMonitorInfoW, HDC, HMONITOR, MONITORINFO};
    use windows_sys::Win32::Security::{GetTokenInformation, TokenElevation, TOKEN_ELEVATION, TOKEN_QUERY};
    use windows_sys::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};
    use windows_sys::Win32::UI::HiDpi::{
        GetDpiForMonitor, SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, MDT_EFFECTIVE_DPI,
    };
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
        SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYEVENTF_KEYUP, VK_ESCAPE, VK_RETURN,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        CreateWindowExW, DestroyWindow, DispatchMessageW, GetCursorPos, PeekMessageW, TranslateMessage,
        MONITORINFOF_PRIMARY, MSG, PM_REMOVE, WS_OVERLAPPEDWINDOW, WS_VISIBLE,
    };
    use xdive_hands::starts::{Here, Seal, Starts};
    use xdive_hands::{Checks, Door, Files, Hand, May, Out, Programs, Rule, Signed, Until, Yes};
    use xdive_hands_screen::Screen;

    struct Opts {
        out_dir: PathBuf,
        desktop: bool,
        interactive: bool,
        check_hello: bool,
    }

    fn parse_args() -> Opts {
        let mut opts = Opts {
            out_dir: PathBuf::from("xdive-probe-out"),
            desktop: false,
            interactive: false,
            check_hello: false,
        };
        let mut args = std::env::args().skip(1);
        while let Some(arg) = args.next() {
            match arg.as_str() {
                "--out" => {
                    if let Some(p) = args.next() {
                        opts.out_dir = PathBuf::from(p);
                    }
                }
                "--desktop" => opts.desktop = true,
                "--interactive" => {
                    opts.desktop = true;
                    opts.interactive = true;
                    opts.check_hello = true;
                }
                "--check-hello" => opts.check_hello = true,
                _ => {}
            }
        }
        opts
    }

    pub fn run() {
        unsafe { SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
        let opts = parse_args();
        let _ = fs::create_dir_all(&opts.out_dir);

        let mut report = json!({});
        report["system"] = probe_system();
        report["c4_door_and_conpty"] = probe_door_and_conpty();
        report["c4_files"] = probe_files();
        report["c7_starts"] = probe_starts();
        report["c13_stop_hook"] = probe_stop_hook();
        report["c26_real_hand"] = probe_real_hand(opts.check_hello, opts.interactive);
        report["c11_c13_screen"] = probe_screen(opts.desktop);

        let report_path = opts.out_dir.join("probe-report.json");
        fs::write(&report_path, serde_json::to_string_pretty(&report).unwrap()).unwrap();
        println!("{}", serde_json::to_string_pretty(&report).unwrap());
        println!("\nSaved report to {}", report_path.display());
    }

    fn is_elevated() -> bool {
        unsafe {
            let mut token = std::ptr::null_mut();
            if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
                return false;
            }
            let mut elev = TOKEN_ELEVATION { TokenIsElevated: 0 };
            let mut ret = 0u32;
            let ok = GetTokenInformation(
                token,
                TokenElevation,
                (&raw mut elev).cast(),
                size_of::<TOKEN_ELEVATION>() as u32,
                &mut ret,
            );
            CloseHandle(token);
            ok != 0 && elev.TokenIsElevated != 0
        }
    }

    unsafe extern "system" fn mon_cb(hm: HMONITOR, _: HDC, _: *mut RECT, lp: LPARAM) -> BOOL {
        let out = unsafe { &mut *(lp as *mut Vec<Value>) };
        let mut info: MONITORINFO = unsafe { std::mem::zeroed() };
        info.cbSize = size_of::<MONITORINFO>() as u32;
        if unsafe { GetMonitorInfoW(hm, &mut info) } != 0 {
            let (mut dx, mut dy) = (96u32, 96u32);
            let _ = unsafe { GetDpiForMonitor(hm, MDT_EFFECTIVE_DPI, &mut dx, &mut dy) };
            out.push(json!({
                "primary": (info.dwFlags & MONITORINFOF_PRIMARY) != 0,
                "rect": [info.rcMonitor.left, info.rcMonitor.top, info.rcMonitor.right, info.rcMonitor.bottom],
                "width": info.rcMonitor.right - info.rcMonitor.left,
                "height": info.rcMonitor.bottom - info.rcMonitor.top,
                "dpi_x": dx,
                "dpi_y": dy,
                "scale_percent": (dx * 100) / 96,
            }));
        }
        1
    }

    fn probe_system() -> Value {
        let ver = Command::new("cmd.exe")
            .args(["/C", "ver"])
            .output()
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
            .unwrap_or_default();
        let build = Command::new("powershell.exe")
            .args([
                "-NoProfile",
                "-Command",
                "(Get-ItemProperty 'HKLM:\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion') | Select-Object ProductName,DisplayVersion,CurrentBuild,UBR | ConvertTo-Json -Compress",
            ])
            .output()
            .ok()
            .and_then(|o| serde_json::from_slice::<Value>(&o.stdout).ok())
            .unwrap_or(Value::Null);
        let mut monitors: Vec<Value> = Vec::new();
        unsafe {
            EnumDisplayMonitors(
                std::ptr::null_mut(),
                std::ptr::null(),
                Some(mon_cb),
                (&raw mut monitors) as LPARAM,
            );
        }
        json!({
            "ver": ver,
            "windows_version": build,
            "is_elevated_admin": is_elevated(),
            "monitors": monitors,
        })
    }

    fn base_env() -> BTreeMap<OsString, OsString> {
        let root = std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into());
        let sys32 = format!(r"{root}\System32");
        BTreeMap::from([
            ("SystemRoot".into(), root.clone().into()),
            ("WINDIR".into(), root.into()),
            ("PATH".into(), format!(r"{sys32};{sys32}\WindowsPowerShell\v1.0").into()),
            ("COMSPEC".into(), format!(r"{sys32}\cmd.exe").into()),
        ])
    }

    fn open_door(dir: &PathBuf) -> (Door, xdive_hands::Owner, String) {
        let _ = fs::create_dir_all(dir.join("xdive-own"));
        let _ = fs::create_dir_all(dir.join("home"));
        let files = Files::new(dir.join("kept"), 16 << 20, vec![dir.join("xdive-own")]).unwrap();
        let progs = Programs::new(base_env(), dir.join("home"));
        let checks = Checks {
            proof: Box::new(|_, _, _, _| true),
            rules: Box::new(|_, _| Rule::Go),
        };
        let (door, owner) = Door::open(checks, vec![Arc::new(progs), Arc::new(files)]).unwrap();
        let yes = owner.yes(Yes {
            guest: "probe".into(),
            may: May::Anything,
            and_theirs: false,
            asks_nothing: false,
            until: Until::Stopped,
        });
        let page = door.name(yes, "probe").unwrap();
        (door, owner, page)
    }

    fn probe_door_and_conpty() -> Value {
        let dir = std::env::temp_dir().join(format!("xdive-probe-c4-{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        let dir = dir.canonicalize().unwrap();
        let (door, _owner, page) = open_door(&dir);
        let how = door.can()["can"][0]["here"]["stopped_as_a"].clone();

        // ConPTY live test + resize + stop
        let mut ans = door.ask(Signed {
            guest: "probe".into(),
            name: page.clone(),
            number: 1,
            action: "terminal".into(),
            body: json!({"program": "cmd.exe", "rows": 24, "columns": 80}).to_string(),
            signature: String::new(),
        });
        let num = ans.number;
        let t0 = Instant::now();
        while door.left().is_empty() && t0.elapsed() < Duration::from_secs(5) {
            std::thread::sleep(Duration::from_millis(5));
        }
        let resized = door
            .ask(Signed {
                guest: "probe".into(),
                name: page.clone(),
                number: 2,
                action: "resize".into(),
                body: json!({"ask": num, "rows": 40, "columns": 120}).to_string(),
                signature: String::new(),
            })
            .last();
        let _ = door
            .ask(Signed {
                guest: "probe".into(),
                name: page.clone(),
                number: 3,
                action: "type".into(),
                body: json!({"ask": num, "text": "echo PROBE_CONPTY_OK\r\n"}).to_string(),
                signature: String::new(),
            })
            .last();
        let mut seen = String::new();
        let deadline = Instant::now() + Duration::from_secs(10);
        while !seen.contains("PROBE_CONPTY_OK") && Instant::now() < deadline {
            if let Some(Out::Bytes("output", b)) = ans.next() {
                seen.push_str(&String::from_utf8_lossy(&b));
            } else {
                break;
            }
        }
        let stop_t0 = Instant::now();
        let left_after_stop = door.stop("probe");
        let stop_ms = stop_t0.elapsed().as_secs_f64() * 1000.0;
        let end_out = ans.last();
        drop(door);
        let _ = fs::remove_dir_all(&dir);
        json!({
            "stopped_as_a": how,
            "conpty_marker_seen": seen.contains("PROBE_CONPTY_OK"),
            "conpty_resize_ok": matches!(resized, Some(Out::Done(_))),
            "stop_ms": stop_ms,
            "left_after_stop": left_after_stop.len(),
            "terminal_end": format!("{end_out:?}"),
        })
    }

    fn probe_files() -> Value {
        let dir = std::env::temp_dir().join(format!("xdive-probe-files-{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        let dir = dir.canonicalize().unwrap();
        let (door, _owner, page) = open_door(&dir);
        let target = dir.join("doc.txt").to_string_lossy().to_string();
        let w = door
            .ask(Signed {
                guest: "probe".into(),
                name: page.clone(),
                number: 1,
                action: "write".into(),
                body: json!({"path": target, "text": "v1"}).to_string(),
                signature: String::new(),
            })
            .last();
        let c = door
            .ask(Signed {
                guest: "probe".into(),
                name: page.clone(),
                number: 2,
                action: "change".into(),
                body: json!({"path": target, "old": "v1", "new": "v2"}).to_string(),
                signature: String::new(),
            })
            .last();
        let undo_id = match &c {
            Some(Out::Done(v)) => v["undo"].as_u64(),
            _ => None,
        };
        let u = undo_id.and_then(|id| {
            door.ask(Signed {
                guest: "probe".into(),
                name: page.clone(),
                number: 3,
                action: "undo".into(),
                body: json!({"undo": id}).to_string(),
                signature: String::new(),
            })
            .last()
        });
        let closed_try = door
            .ask(Signed {
                guest: "probe".into(),
                name: page.clone(),
                number: 4,
                action: "write".into(),
                body: json!({"path": dir.join("XDIVE-OWN\\x.txt").to_string_lossy(), "text": "no"}).to_string(),
                signature: String::new(),
            })
            .last();
        let after_undo = fs::read_to_string(&target).unwrap_or_default();
        drop(door);
        let _ = fs::remove_dir_all(&dir);
        json!({
            "write_ok": matches!(w, Some(Out::Done(_))),
            "change_ok": matches!(c, Some(Out::Done(_))),
            "undo_ok": matches!(u, Some(Out::Done(_))) && after_undo == "v1",
            "case_insensitive_closed_refused": matches!(closed_try, Some(Out::Refused(_))),
        })
    }

    fn test_seal() -> Seal {
        fn sum(of: &[u8]) -> [u8; 8] {
            let mut h = DefaultHasher::new();
            ("probe-seal", of).hash(&mut h);
            h.finish().to_be_bytes()
        }
        Seal {
            seal: Box::new(|b| [&sum(b)[..], b].concat()),
            open: Box::new(|b| b.split_at_checked(8).filter(|(s, t)| *s == sum(t)).map(|(_, t)| t.to_vec())),
        }
    }

    fn probe_starts() -> Value {
        let dir = std::env::temp_dir().join(format!("xdive-probe-starts-{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        let kept = dir.join("kept");
        let t0 = Instant::now();
        let here_res = Starts::here(kept, test_seal());
        let (look_ms, cant_see, err) = match here_res {
            Ok(s) => {
                let look = s.look();
                (t0.elapsed().as_secs_f64() * 1000.0, look.cant_see().to_vec(), None)
            }
            Err(e) => (0.0, vec![], Some(e)),
        };

        // Real HKCU registry roundtrip on a temporary probe key (cleaned up immediately)
        let subkey = format!(r"HKCU\Software\xDiveProbeTest-{}", std::process::id());
        let _ = Command::new("reg.exe").args(["add", &subkey, "/f"]).status();
        let rows = json!({
            "rows": [{ "id": "probe-reg", "kind": "Probe key", "read": { "registry": { "keys": [subkey] } } }],
            "cant_see": []
        })
        .to_string();
        let reg_ok = (|| -> Result<bool, String> {
            let s = Starts::with(&rows, Here::this(), dir.join("reg-kept"), test_seal())?;
            let before = s.look();
            let ok = Command::new("reg.exe")
                .args(["add", &subkey, "/v", "ProbeVal", "/t", "REG_SZ", "/d", r"C:\Temp\p.exe", "/f"])
                .status()
                .map_err(|e| e.to_string())?
                .success();
            if !ok {
                return Ok(false);
            }
            let news = s.look().since(&before);
            if news.items.len() != 1 {
                return Ok(false);
            }
            let rem = s.remove(&before, &news.items[0])?;
            if !s.look().since(&before).is_empty() {
                return Ok(false);
            }
            s.undo(rem.undo)?;
            let again = s.look().since(&before);
            if again.items.len() != 1 {
                return Ok(false);
            }
            s.remove(&before, &again.items[0])?;
            Ok(s.look().since(&before).is_empty())
        })();
        let _ = Command::new("reg.exe").args(["delete", &subkey, "/f"]).status();
        let _ = fs::remove_dir_all(&dir);
        json!({
            "here_look_ms": look_ms,
            "here_cant_see_count": cant_see.len(),
            "here_cant_see": cant_see,
            "here_err": err,
            "registry_roundtrip_ok": reg_ok.unwrap_or(false),
        })
    }

    fn send_vk(vk: u16) {
        let down = INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: vk,
                    wScan: 0,
                    dwFlags: 0,
                    time: 0,
                    dwExtraInfo: 0,
                },
            },
        };
        let up = INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: vk,
                    wScan: 0,
                    dwFlags: KEYEVENTF_KEYUP,
                    time: 0,
                    dwExtraInfo: 0,
                },
            },
        };
        unsafe { SendInput(2, [down, up].as_ptr(), size_of::<INPUT>() as i32) };
    }

    fn probe_stop_hook() -> Value {
        let checks = Checks {
            proof: Box::new(|_, _, _, _| true),
            rules: Box::new(|_, _| Rule::Go),
        };
        let (door, _owner) = Door::open(checks, vec![]).unwrap();
        match StopHook::start(door.stopper()) {
            Ok(hook) => {
                send_vk(VK_ESCAPE);
                std::thread::sleep(Duration::from_millis(80));
                send_vk(VK_ESCAPE);
                std::thread::sleep(Duration::from_millis(150));
                let injected = hook.injected_escapes();
                let stops = hook.physical_stops();
                drop(hook);
                json!({
                    "hook_installed": true,
                    "injected_escapes_seen": injected,
                    "physical_stops_triggered_by_injected": stops,
                    "passed": injected >= 2 && stops == 0,
                })
            }
            Err(e) => json!({ "hook_installed": false, "error": e }),
        }
    }

    fn make_window(visible: bool) -> HWND {
        let class: Vec<u16> = "STATIC\0".encode_utf16().collect();
        let title: Vec<u16> = "xDive Windows Probe\0".encode_utf16().collect();
        let style = if visible { WS_OVERLAPPEDWINDOW | WS_VISIBLE } else { WS_OVERLAPPEDWINDOW };
        unsafe {
            CreateWindowExW(
                0,
                class.as_ptr(),
                title.as_ptr(),
                style,
                120,
                120,
                420,
                180,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::null(),
            )
        }
    }

    fn probe_real_hand(check_hello: bool, interactive: bool) -> Value {
        let words = xdive_real_hand::control("Sam");
        let blocked = xdive_real_hand::ask(&xdive_real_hand::Ask {
            words: &words,
            window: 0,
            somebody_was_in: true,
        });
        if !check_hello {
            return json!({
                "somebody_was_in_result": format!("{blocked:?}"),
                "hello_checked": false,
                "note": "pass --check-hello (headless) or --interactive (real Win11 desktop) to call UserConsentVerifier with a real HWND",
            });
        }
        let hwnd = make_window(interactive);
        let hwnd_isize = hwnd as isize;
        let done = Arc::new(AtomicBool::new(false));
        let done_bg = done.clone();
        let words_bg = words.clone();
        let handle = std::thread::spawn(move || {
            let ans = xdive_real_hand::ask(&xdive_real_hand::Ask {
                words: &words_bg,
                window: hwnd_isize,
                somebody_was_in: false,
            });
            done_bg.store(true, SeqCst);
            ans
        });

        let mut sent_synthetic_enter = false;
        let t0 = Instant::now();
        // Pump window messages while the background thread runs UserConsentVerifier.
        while !done.load(SeqCst) {
            unsafe {
                let mut msg: MSG = std::mem::zeroed();
                while PeekMessageW(&mut msg, std::ptr::null_mut(), 0, 0, PM_REMOVE) != 0 {
                    TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                }
            }
            // In interactive mode, test C26 Q3 after 2.5s: can an ordinary process press Enter to approve Hello?
            if interactive && !sent_synthetic_enter && t0.elapsed() > Duration::from_millis(2500) {
                sent_synthetic_enter = true;
                send_vk(VK_RETURN);
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let answer = handle.join().unwrap();
        if !hwnd.is_null() {
            unsafe { DestroyWindow(hwnd) };
        }
        json!({
            "somebody_was_in_result": format!("{blocked:?}"),
            "hwnd_nonzero": !hwnd.is_null(),
            "hello_checked": true,
            "interactive": interactive,
            "synthetic_enter_attempted": sent_synthetic_enter,
            "elapsed_ms": t0.elapsed().as_secs_f64() * 1000.0,
            "result": format!("{answer:?}"),
        })
    }

    fn probe_screen(desktop: bool) -> Value {
        let screen = match Screen::open() {
            Ok(s) => Arc::new(s),
            Err(e) => return json!({ "opened": false, "error": e }),
        };
        let tool_names: Vec<String> = screen.can().into_iter().map(|c| c.name).collect();
        let checks = Checks {
            proof: Box::new(|_, _, _, _| true),
            rules: Box::new(|_, _| Rule::Go),
        };
        let (door, owner) = Door::open(checks, vec![screen]).unwrap();
        let windows_out = owner.ask("list_windows", json!({})).last();
        let apps_out = owner.ask("list_apps", json!({})).last();

        let window_count = match &windows_out {
            Some(Out::Done(v)) => v["windows"].as_array().map(|a| a.len()).unwrap_or(0),
            _ => 0,
        };
        let app_sample: Vec<Value> = match &apps_out {
            Some(Out::Done(v)) => v["apps"]
                .as_array()
                .into_iter()
                .flatten()
                .take(8)
                .map(|a| json!({"name": a["name"], "launch_path": a["launch_path"]}))
                .collect(),
            _ => vec![],
        };

        let mut desktop_bench = Value::Null;
        if desktop {
            desktop_bench = bench_notepad_pointer_and_stop(&door, &owner);
        }

        json!({
            "opened": true,
            "tool_count": tool_names.len(),
            "window_count": window_count,
            "app_sample": app_sample,
            "desktop_bench": desktop_bench,
        })
    }

    fn cursor_pos() -> (i32, i32) {
        let mut pt = POINT { x: 0, y: 0 };
        unsafe { GetCursorPos(&mut pt) };
        (pt.x, pt.y)
    }

    /// Runs PLAN C13's pointer-stealing & typing-stop measurements against a freshly launched Notepad.
    fn bench_notepad_pointer_and_stop(door: &Door, owner: &xdive_hands::Owner) -> Value {
        let mut child = match Command::new("notepad.exe").spawn() {
            Ok(c) => c,
            Err(e) => return json!({"error": format!("failed to launch notepad: {e}")}),
        };
        let pid = child.id() as i64;
        let deadline = Instant::now() + Duration::from_secs(8);
        let mut win_id: Option<u64> = None;
        while Instant::now() < deadline && win_id.is_none() {
            if let Some(Out::Done(v)) = owner.ask("list_windows", json!({})).last() {
                if let Some(arr) = v["windows"].as_array() {
                    for w in arr {
                        if w["pid"].as_i64() == Some(pid)
                            || w["app_name"]
                                .as_str()
                                .is_some_and(|n| n.to_lowercase().contains("notepad"))
                        {
                            win_id = w["window_id"]
                                .as_u64()
                                .or_else(|| w["window_id"].as_str().and_then(|s| s.parse().ok()));
                            if win_id.is_some() {
                                break;
                            }
                        }
                    }
                }
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        let Some(window_id) = win_id else {
            let _ = child.kill();
            return json!({"error": "notepad window not found in list_windows"});
        };

        // Read window state to find editable element
        let state = owner
            .ask(
                "get_window_state",
                json!({"pid": pid, "window_id": window_id, "include_screenshot": true}),
            )
            .last();
        let edit_token = match &state {
            Some(Out::Done(v)) => v["elements"]
                .as_array()
                .into_iter()
                .flatten()
                .find(|e| {
                    let role = e["role"].as_str().unwrap_or("").to_lowercase();
                    role.contains("edit") || role.contains("document") || role.contains("text")
                })
                .and_then(|e| e["element_token"].as_str().map(str::to_owned)),
            _ => None,
        };

        // Measure 1ms cursor movement during 25 clicks by element_token (default background)
        let mut by_name_moved = 0u32;
        let mut by_name_ok = 0u32;
        if let Some(token) = &edit_token {
            for _ in 0..25 {
                let start_pos = cursor_pos();
                let stop_poll = Arc::new(AtomicBool::new(false));
                let moved = Arc::new(AtomicBool::new(false));
                let sp = stop_poll.clone();
                let mv = moved.clone();
                let poller = std::thread::spawn(move || {
                    while !sp.load(SeqCst) {
                        if cursor_pos() != start_pos {
                            mv.store(true, SeqCst);
                        }
                        std::thread::sleep(Duration::from_millis(1));
                    }
                });
                let res = owner.ask("click", json!({"element_token": token})).last();
                stop_poll.store(true, SeqCst);
                let _ = poller.join();
                if matches!(res, Some(Out::Done(_))) {
                    by_name_ok += 1;
                }
                if moved.load(SeqCst) {
                    by_name_moved += 1;
                }
            }
        }

        // Measure typing + mid-typing stop
        let stop_result = if let Some(token) = &edit_token {
            let long_text = "abcdefghij".repeat(60);
            let ans = owner.ask("type_text", json!({"element_token": token, "text": long_text}));
            std::thread::sleep(Duration::from_millis(150));
            let st0 = Instant::now();
            door.stop_everyone();
            let stop_ms = st0.elapsed().as_secs_f64() * 1000.0;
            let end = ans.last();
            json!({"stop_ms": stop_ms, "end": format!("{end:?}")})
        } else {
            json!({"skipped": "no edit element token"})
        };

        let _ = child.kill();
        let _ = child.wait();
        json!({
            "notepad_pid": pid,
            "notepad_window_id": window_id,
            "edit_token_found": edit_token.is_some(),
            "clicks_by_name_ok": by_name_ok,
            "clicks_by_name_pointer_moved": by_name_moved,
            "typing_stop": stop_result,
        })
    }
}
