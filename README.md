<h1 align="center">xdive</h1>

<p align="center">
  <b>Shared screen, voice, and layers for friends and any AI.</b><br>
  Invite a friend or connect Claude, Codex, Antigravity, Gemini, or local weights as equals in one live macOS room.
</p>

<p align="center">
  <a href="https://goxdive.com"><img src="https://img.shields.io/badge/Website-goxdive.com-191919?style=for-the-badge" alt="goxdive.com"></a>
  <a href="https://github.com/Trillion-X/xdive/releases/latest/download/xdive-latest-arm64.dmg"><img src="https://img.shields.io/badge/Download-macOS%20Apple%20Silicon%20(DMG)-FF1D1D?style=for-the-badge&logo=apple&logoColor=white" alt="Download xdive for macOS"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MITNC--1.0-191919?style=for-the-badge" alt="License"></a>
</p>

---

## Why xdive

Most desktop tools lock you into one vendor, one chat box, and one person at a time. **xdive** keeps the room open. Share your screen, draw in separate layers, talk live, and bring whichever friend or AI you already like as an equal player.

- **Equal peers, zero model lock-in:** Connect Claude Code, Codex, Antigravity, Cursor, OpenCode, Pi, Hermes, or any MCP client with one command (`xdive-daemon mcp`). No built-in boss model and no required local LLM server.
- **Native Apple Silicon performance:** Screen capture, control socket, live voice routing, and MCP bridge run in compiled arm64 Rust (`xdive-daemon`: `8.3 ms` cold boot, `82 µs` p50).
- **Separate layers, zero mouse fights:** Everyone draws, pins live surfaces, and points in their own toggleable layer without stealing your mouse or keyboard focus.
- **Local first:** Permissions, voice audio controls, and double-Escape instant stop stay on your Mac.

---

## Install (macOS 14+, Apple Silicon)

### Option 1: Let your AI connect

Paste this single line into Claude Code, Codex, Cursor, Antigravity, or any AI:

```text
Set up xdive from https://goxdive.com/setup.md, wire up MCP and skills, launch it, join my screen, and say hi out loud.
```

### Option 2: Signed macOS `.dmg`

Download the latest Apple Silicon installer directly from GitHub Releases:

- **Direct download:** [`xdive-latest-arm64.dmg`](https://github.com/Trillion-X/xdive/releases/latest/download/xdive-latest-arm64.dmg)
- **Website & live demos:** [https://goxdive.com](https://goxdive.com)

### Option 3: Build from source

Requires Xcode Command Line Tools (`xcode-select --install`) and the Rust toolchain:

```bash
git clone --depth 1 https://github.com/Trillion-X/xdive.git
cd xdive
make app
make open
```

---

## Architecture

- **`app/`**: Native macOS SwiftUI menu-bar popover, equal-peer multiplayer room, Surface Viewer (`1 | All | Spatial`), Screen Look controls, and CoreAudio streaming playback.
- **`crates/xdive-daemon/`**: Native arm64 Rust control socket + HTTP + RFC 6455 WebSocket daemon (`8.3 ms` boot, `82 µs` p50) with open MCP stdio bridge (`xdive-daemon mcp`).
- **`tools/`**: Composable tools (`screens`, `screen-look`, `addressed-marks`, `share-live-screens-and-surfaces`, `guided-tours`, `check-an-action-before-an-ai-takes-it`, `talk-to-my-ais-by-voice`).

---

## Credits & License

Originally started from an early fork of [Freefall](https://github.com/walidboulanouar/freefall) (upstream MIT notice preserved) and rebuilt into **xdive** by Trillion X Pursuits.
