# capture-the-screen

Screen capture for an AI's eyes: grab one display (ScreenCaptureKit on macOS 14+, mss elsewhere), keep only changed
frames (change gate with a heartbeat), adapt resolution (`1024px` routine / `1280px` detail & annotation), map `0-1000`
normalized coordinates, enforce click-retry backoff, watch fast local frame deltas at `30-60 Hz` in a changed-frame ring
buffer to feed `1-2 FPS` duplex cloud models (GPT-Live-1.2 / Gemini Live), downscale, JPEG-encode, and push frames into
a frame ring that readers can wait on. Also lists displays and the cursor position (Quartz on macOS, Win32 on Windows).

Pure DATA policy: `read-data/capture-policy.json` (resolution tiers, 0-1000 coordinate bounds, click-retry backoff
schedule verified from Benson v0.5.5 MIT, and 30-60 Hz ring buffer thresholds).

Python package: `do-work/capture_the_screen/` (import it with `do-work` on `sys.path`).

- `backends.py` grab one display: `make_backend`, `SCKBackend`, `MSSBackend`, `CaptureError`
- `capturer.py` the capture loop (`Capturer`, including optional `resolution_mode` & `set_resolution_mode`), with an injected clock that has `now()`
- `gate.py` `ChangeGate`, `fit_size`, `downscale`, `encode_jpeg`, `diff_score`
- `policy.py` `load_capture_policy`, `select_resolution`, `select_max_edge`, `CoordinateMapper`, `ClickRetryPolicy`, `ResolutionSpec`, `RetryDecision`, `NormalizedPoint`, `NormalizedBox`
- `ring_buffer.py` `ChangedFrameRingBuffer`, `BufferedFrame`, `ChangeMetrics`, `measure_change` (`30-60 Hz` local change-detection keyframe picker for `1-2 FPS` duplex cloud models)
- `ring.py` `FrameRing`: ring of frames, `wait_first`, `wait_change_after`, `shows_after`, `META_GRACE_S`
- `displays.py` / `displays_win.py` `list_displays`, `cursor_position`, `display_at`, `pick_display`
- `types.py` `DisplayGeometry`, `Frame`, `Clock` (the tool's own small types)

Native platform backends:

- `do-work/swift/`: macOS Swift `FrameGate` change detector.
- `do-work/native/windows/`: Windows.Graphics.Capture (WGC) + Direct3D11 + DXGI + WIC JPEG (`capture.rs`, `jpeg.rs`, `frame.rs`).
- `do-work/native/linux/`: X11 Root/Composite/Damage/RandR + Wayland ScreenCast Portal + PipeWire SHM/DMA-BUF (`x11_capture.rs`, `portal.rs`, `portal_dbus.rs`, `pw.rs`, `pixels.rs`, `display.rs`). See `do-work/native/PROVENANCE.json`.

Run unit tests:

    pytest test/

Run once to prove it on a Mac (Screen Recording permission for the app that runs it):

    uv run --with pyobjc-framework-ScreenCaptureKit --with mss python do-work/capture-once.py OUT.png

Moved from Freefall src/freefall/capture (Freefall tools/capture-the-screen is its copy).
