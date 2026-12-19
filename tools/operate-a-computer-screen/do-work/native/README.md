# Native Windows & Linux Input, Accessibility & Window Bindings (`tool:operate-a-computer-screen`)

Preserved real, non-stub OS bindings moved from the retired `clients/freefall-windows` and `clients/freefall-linux` Rust crates under L101 so no cross-platform OS capability is lost.

## Windows (`windows/`)
- `ax.rs` & `uia.rs`: Windows UI Automation (`IUIAutomation` COM, cache requests, `InvokePattern`, `TogglePattern`, `SelectionItemPattern`, `ExpandCollapsePattern`, `ValuePattern`, `LegacyIAccessiblePattern`, password field protection, Store app CoreWindow handling).
- `input.rs`, `background.rs`, `keys.rs`: Background Win32 window messages (`WM_KEYDOWN/UP/CHAR/MOUSE*`), HKL keyboard layout resolution, tagged `SendInput` drive input (`TYPE_GAP_MS = 15`).
- `monitor.rs` & `hooks.rs`: Low-level `SetWindowsHookExW` user-interrupt monitor ignoring `EVENT_TAG`.
- `winlist.rs`, `probe.rs`, `mod.rs`: `EnumWindows`, `DWMWA_CLOAKED`, `DWMWA_EXTENDED_FRAME_BOUNDS`, `GetProcessTimes` process identity, COM/DPI init.

## Linux (`linux/`)
- `atspi.rs`, `atspi_dbus.rs`, `ax.rs`: AT-SPI over D-Bus (`zbus =5.13.2`), password field protection, `Action`/`EditableText`/`Component.GrabFocus`.
- `x11.rs`, `input.rs`, `keysyms.rs`, `monitor.rs`: X11 XTest input, keysyms, XInput2 user-interrupt monitor (`x11rb =0.13.2`).
- `windows.rs`, `target.rs`, `proc.rs`: `_NET_CLIENT_LIST_STACKING`, `_NET_WM_PID`, and `/proc/PID/stat` start-time identity.
- `portal.rs` & `portal_dbus.rs`: Wayland `xdg-desktop-portal` RemoteDesktop input over D-Bus (`zbus =5.13.2`).

See `PROVENANCE.json` for exact source paths and pinned crate versions.
