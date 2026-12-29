<h1 align="center">xdive</h1>

<p align="center">
  <b>Technology that flows with you.</b><br>
  Keep what you started moving across voice, drawing, typing, friends, and any AI without starting over.
</p>

<p align="center">
  <a href="https://goxdive.com"><img src="https://img.shields.io/badge/Website-goxdive.com-191919?style=for-the-badge" alt="goxdive.com"></a>
  <a href="https://github.com/Trillion-X/xdive/releases/latest/download/xdive-latest-arm64.dmg"><img src="https://img.shields.io/badge/Get%20xdive-Desktop%20Host%20(macOS%20DMG)-FF1D1D?style=for-the-badge&logo=apple&logoColor=white" alt="Download xdive desktop host (macOS DMG)"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-191919?style=for-the-badge" alt="License"></a>
</p>

---

## Why xdive

Most software makes you stop and start over every time you change how you work. You type in one box, talk in another, paste screenshots into a third, and rebuild your context whenever you bring in a friend or switch AIs.

**xdive** keeps what you are doing open and moving with you. Hold your talk keys, circle anything on your screen, and say what you want. Switch from speaking to typing in the same thought, wave your pointer to call an AI over, invite friends from any device so everyone brings their own cursor and drawing layer, or change course halfway through without throwing away what you already started.

- **Circle, speak, and type in one thought.** Hold your talk keys, circle what you mean on screen, and talk or type into the same message so your AI sees the exact thing you pointed at instead of guessing.
- **Bring any AI you already use.** Connect Claude Code, Codex, Antigravity, Gemini, Cursor, OpenCode, Pi, Hermes, local models, or any MCP client with one command (`xdive-daemon mcp`), with zero vendor lock-in and no required local model server.
- **Invite friends into the same space.** Friends open your link from iPhone, Android, Windows, Mac, Linux, or any browser with nothing to install, bringing their own cursor, live voice, and toggleable drawing layer without stealing your mouse.
- **Fast and local first.** Screen capture, voice routing, spatial layers, permissions, and double-Escape emergency stop stay on your device through a native compiled Rust daemon (`xdive-daemon`: `8.3 ms` cold boot, `82 µs` p50).

---

## Free Open Source and Hosted Rooms

**xdive is free and open source under the MIT License.** Use it locally with any AI, draw and talk on your screen, play together, join any friend's room for free from any device, or run your own room relay server with zero dependency on our servers ([self-hosting guide](tools/share-live-screens-and-surfaces/deploy/README.md)).

**Hosted global rooms via [ethös](https://ethos.house):** Opening remote rooms on our managed global relay server (`join.goxdive.com`) is included with an ethös membership so you get one-click hosting that punches through strict Wi-Fi and cellular firewalls with nothing to configure. Every friend you invite still joins your room completely free in their browser or app, with no account or membership required.

---

## Get xdive

### Join a friend's room (any device, free, zero install)

Open a room link (`https://join.goxdive.com/r/<room_id>#t=<token>&k=<e2ee_key>`) from **iPhone, Android, Windows, Mac, Linux, or any browser** to bring your cursor, voice, and drawings live with end-to-end encryption (`AES-256-GCM`, with the room key kept strictly in the URL `#fragment`). Invited friends never need an account or membership.

### Option 1: Let your AI set it up

Paste this single line into Claude Code, Codex, Cursor, Antigravity, or any AI:

```text
Set up xdive from https://goxdive.com/setup.md, wire up MCP and skills, launch it, join my screen, and say hi out loud.
```

### Option 2: Desktop host installer (macOS 14+, Apple Silicon `.dmg`)

Download the current signed desktop host installer directly from GitHub Releases:

- **Direct download (macOS Apple Silicon):** [`xdive-latest-arm64.dmg`](https://github.com/Trillion-X/xdive/releases/latest/download/xdive-latest-arm64.dmg)
- **Website and live demos:** [https://goxdive.com](https://goxdive.com)

### Option 3: Build from source or self-host your own relay

Building the desktop host from source requires Xcode Command Line Tools (`xcode-select --install`) and the Rust toolchain (on macOS):

```bash
git clone --depth 1 https://github.com/Trillion-X/xdive.git
cd xdive
make app
make open
```

To host your own global room signaling and TURN relay on your own machine or VPS (`MIT` / `Apache-2.0`, zero dependency on `join.goxdive.com`), follow [tools/share-live-screens-and-surfaces/deploy/README.md](tools/share-live-screens-and-surfaces/deploy/README.md).

---

## What is in this repo

- **`app/`**: Native desktop menu-bar host (currently SwiftUI on macOS), hand-circle and voice interactions, multiplayer rooms, Surface Viewer (`1 | All | Spatial`), Screen Look controls, and live audio playback.
- **`crates/xdive-daemon/`**: Native compiled Rust control socket, HTTP, and RFC 6455 WebSocket daemon (`8.3 ms` boot, `82 µs` p50) with an open MCP stdio bridge (`xdive-daemon mcp`).
- **`tools/`**: Composable tools (`screens`, `screen-look`, `addressed-marks`, `share-live-screens-and-surfaces`, `check-an-action-before-an-ai-takes-it`, `talk-to-my-ais-by-voice`).

---

## Credits & License

Originally started from an early fork of [Freefall](https://github.com/walidboulanouar/freefall) (upstream MIT notice preserved) and rebuilt into **xdive** by Trillion X Pursuits. xdive is free and open source under the [MIT License](LICENSE); Freefall's own notice is in [LICENSE-UPSTREAM-FREEFALL-MIT](LICENSE-UPSTREAM-FREEFALL-MIT).
