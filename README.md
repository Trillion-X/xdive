<h1 align="center">xdive</h1>

<p align="center">
  <b>Open-source Skydive for teams.</b><br>
  One shared macOS desktop where friends, coworkers, and every AI tool see, draw, and work live together.
</p>

<p align="center">
  <a href="https://goxdive.com"><img src="https://img.shields.io/badge/Website-goxdive.com-191919?style=for-the-badge" alt="goxdive.com"></a>
  <a href="https://github.com/Trillion-X/xdive/releases/latest/download/xdive-latest-arm64.dmg"><img src="https://img.shields.io/badge/Download-macOS%20Apple%20Silicon%20(DMG)-FF1D1D?style=for-the-badge&logo=apple&logoColor=white" alt="Download xdive for macOS"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MITNC--1.0-191919?style=for-the-badge" alt="License"></a>
</p>

---

## Why xdive

Most desktop agents lock you into one vendor, one chat box, and one person at a time. **xdive** gives your whole team — humans and any AI tool you already use — separate toggleable screen layers, shared cursors, spatial voice, and live background workspaces on macOS.

- **Works with 22+ AI tools & local models:** Connect Claude Code, Codex, Antigravity, Cursor, OpenCode, Pi, Hermes, Splash / MLX, Ollama, or any MCP agent with one command.
- **Native Apple Silicon performance:** Core control socket, wake hearing mailbox, turn router, and Decide-Once safety policy run in compiled arm64 Rust (`xdive-daemon`: `8.3 ms` cold boot, `82 µs` p50).
- **Separate layers, zero mouse fights:** Friends, coworkers, and AIs draw, pin live screens, and work in their own layers without stealing your mouse or keyboard focus.
- **Your memory & rules stay yours:** Local SQLite FTS5 + own-database sync, Decide-Once auto-approve policy, and double-Escape instant stop.

---

## Install (macOS 14+, Apple Silicon)

### Option 1 — Let your AI set it up (recommended)

Paste this single line into Claude Code, Codex, Cursor, Antigravity, or any AI agent:

```text
Set up xdive from https://goxdive.com/setup.md, wire up MCP and skills, launch it, join my screen, and say hi out loud.
```

### Option 2 — Signed macOS `.dmg`

Download the latest Apple Silicon installer directly from GitHub Releases:

- **Direct download:** [`xdive-latest-arm64.dmg`](https://github.com/Trillion-X/xdive/releases/latest/download/xdive-latest-arm64.dmg)
- **Website & live demos:** [https://goxdive.com](https://goxdive.com)

### Option 3 — Build from source

Requires Xcode Command Line Tools (`xcode-select --install`), Rust toolchain (optional for native `xdive-daemon`), and Python 3.11+ or [uv](https://docs.astral.sh/uv/):

```bash
git clone --depth 1 https://github.com/Trillion-X/xdive.git
cd xdive
make app
make open
```

---

## Architecture

- **`app/`** — Native macOS SwiftUI menu-bar app, Liquid Glass popover, Surface Viewer (`1 | All | Spatial`), Screen Look controls, and CoreAudio streaming playback.
- **`crates/xdive-daemon/`** — Native arm64 Rust control socket + HTTP + RFC 6455 WebSocket daemon (`8.3 ms` boot, `82 µs` p50) dynamically loading canonical Rust engines (`libwake_hearing_engine.dylib`, `libturn_router.dylib`, `libaction_gate.dylib`).
- **`tools/`** — Composable Trillion tools (`screens` with dynamic `tools/ui` A2UI catalog, `screen-look`, `addressed-marks`, `share-live-screens-and-surfaces`, `guided-tours`, `check-an-action-before-an-ai-takes-it`, `talk-to-my-ais-by-voice`).

---

## Credits & License

Originally started from an early fork of [Freefall](https://github.com/walidboulanouar/freefall) (upstream MIT notice preserved) and rebuilt into **xdive** by Trillion X Pursuits.
