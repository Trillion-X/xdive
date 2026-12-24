# operate-a-computer-screen

Cross-platform OS screen input, coordinate mapping, window focus, accessibility inspection, and listen-only user-interrupt monitoring.

## Modules (`do-work/operate_a_computer_screen/`)

- `keys.py`: Canonical key names, aliases, macOS ANSI virtual key codes, modifier flags, and combo parsing (`normalize_key`, `parse_combo`, `flags_for`).
- `mapping.py`: Pure coordinate mapping between downscaled screenshot pixels and global display points (`Mapping`).
- `events.py`: Pure command-to-OS-event planner (`OSEvent`, `HeldState`, `plan_events`, `release_all`).
- `executor.py`: Async command executor (`Executor`, `ExecResult`, `type_refusal`) with kill-switch checks, cursor preview hooks, step logging hooks, and safe held-input release.
- `backend.py`: Platform input backend selector (`make_input_backend`, `live_backend`).
- `quartz.py`: macOS live `QuartzBackend` (tagged `CGEvent` posting) and `DryRunBackend`.
- `windows.py`: Windows live `WindowsBackend` (tagged `SendInput` via `ctypes`, `VK_NAMES`, `normalize_absolute`).
- `_win32.py`: Shared Windows `OUR_TAG` marker and per-monitor DPI awareness setup.
- `focus.py`: Frontmost application tracking and refocusing (`FrontApp`, `MacFrontApp`, `bring_to_front`, `make_front_app`).
- `ax.py`: macOS Accessibility element inspection and `AXPress` (`AXElement`, `element_chain`, `press`, `is_trusted`).
- `interrupt.py` / `interrupt_win.py`: Listen-only user input monitor (`UserInputMonitor`) that ignores tagged synthetic events and invokes callbacks on real user input or double-Escape stop.

## Running tests

```bash
pytest test/
```
