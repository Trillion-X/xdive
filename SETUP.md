# Trillion + xdive — Steward-AI Setup Guide (`by ethös`)

> **by ethös** — Free, open-source tools from the **ethös** / Trillion X world.
> Built to create more, work anywhere, anytime, for anyone — with **zero proprietary lock-in**, **zero required accounts**, and **zero hosting burden** on anyone else. You own your computer, your database, your files, and your keys.

This document is written so **any Steward AI** (Claude Code, Codex, Cursor, Antigravity, OpenCode, Pi, Goose, Windsurf, or any MCP/CLI agent) can read it and take a person from a blank machine to a verified, working **Trillion + xdive** setup.

---

## Rules for the Steward AI

1. **Ask 2–3 plain-English questions first, then recommend one path.** Never dump infrastructure on someone who just wants a `$0/mo` local Mac setup.
2. **Never lock the user into one vendor.** Every database, sync layer, file store, model provider, and host below is a replaceable DATA recipe. If the user already has a preferred DB, host, or model provider, use theirs.
3. **Never write secrets into files, git history, logs, or chat.** Keys live in environment variables or the user's OS Keychain / secret store.
4. **Do every step you can execute yourself; hand back only human-only steps** (macOS TCC privacy toggles, creating a third-party cloud account if they chose Path 3, pasting an API key).
5. **Prove live health before declaring done.** Every setup ends with real command output (`make demo`, `make doctor`, `readiness.json`, `xdive attach-all --dry-run --json`, and `trillion check` when Trillion is installed).

---

## Step 1 — Ask 2–3 Plain-English Questions

Before installing or provisioning anything, ask the user these questions (keep it conversational and short):

1. **Where do you want this to run?**
   - **Option A — Local-Only (`$0/mo`, recommended default):** Just this Mac. SQLite + local files, optional local speech and local models. Nothing leaves your computer unless you pick a cloud model.
   - **Option B — Multi-Device Sync:** Use it across your Mac and another computer or phone, syncing your own data without paying for a proprietary platform.
   - **Option C — Always-On Cloud (Your Own Account):** Keep an agent/runtime running 24/7 on your own cloud account for webhooks, schedules, and remote access.
2. **Do you already have an AI model key, database, or cloud host you prefer?**
   - Examples: none yet (use offline `fake:demo` or local `ollama`), an existing API key (`OPENROUTER_API_KEY`, `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`, `DEEPSEEK_API_KEY`, `AI_GATEWAY_API_KEY`), or an existing host/DB (Supabase, Neon, Elestio, Fly.io, Railway, Vercel, Netlify, or any Linux VPS).
3. *(Only if they want voice)* **Should your voice stay 100% on your Mac** (offline `parakeet:v3` or local `whisper.cpp`, `$0`) **or use your model provider's speech API?**

### Recommendation Rule

- If the user is unsure, **recommend Path 1 (Local-Only, `$0/mo`)** with on-device speech (`parakeet:v3` on Apple Silicon / Python 3.12–3.13). They can promote the exact same `xdive` + `trillion` setup to Path 2 or Path 3 later without rewriting anything.
- Only recommend **Path 2** if they explicitly need a second device or live peer sharing today.
- Only recommend **Path 3** if they explicitly need 24/7 cloud uptime, public webhooks, or remote schedules today.

---

## Step 2 — Choose Your Path (DATA-Driven Open Recipes)

Treat the table below as open configuration **DATA**, never hardcoded vendor logic. Any row can be swapped without changing `xdive` or `trillion` core code.

```yaml
paths:
  - id: path-1-local-only
    label: "Path 1 — Local-Only ($0/mo)"
    best_for: "Single Mac, zero recurring hosting cost, maximum privacy"
    compute: "This Mac (macOS 14+ Apple Silicon for xdive.app; macOS or Linux for trillion-rust)"
    database:
      default: "SQLite (~/.xdive/tasks.sqlite + user-owned local .sqlite files)"
      cost: "$0/mo"
    files: "Local filesystem (~/ or project folder)"
    models: "Any provider (OpenRouter, Anthropic, OpenAI, Gemini, DeepSeek, Vercel AI Gateway) or local (Ollama, LM Studio, vLLM) or offline fake:demo"
    voice_stt: "On-device parakeet:v3 (670 MB, offline) or whisper-local (127.0.0.1:8178) or provider STT"
    lock_in: "None — 100% local files and open standards"

  - id: path-2-multi-device-sync
    label: "Path 2 — Multi-Device Sync (User-Owned)"
    best_for: "Mac + second laptop/desktop or remote peer screen/voice sessions"
    recipes:
      - name: "SQLite Replication (LiteFS / Turso / libSQL / cr-sqlite)"
        storage: "Local SQLite with user-owned replication (LiteFS on your own node, Turso/libSQL, or CRDT sync via cr-sqlite)"
        when: "You want SQLite simplicity synced across machines"
      - name: "Tailscale / WireGuard Private Mesh"
        network: "Private encrypted mesh between your own computers; reach xdive brain or MCP over private IP/SSH tunnel"
        when: "You own 2+ machines and want zero public internet exposure"
      - name: "Direct WebRTC P2P Shared Surface (built into xdive)"
        command: ".venv/bin/xdive share-surface --host 0.0.0.0 --port 8788 --peer-acl view|draw|control --bridge"
        when: "You want FaceTime-simple peer screen sharing and pixel-locked drawing without a SaaS relay"
      - name: "Self-Hosted Meeting Point / PGSync"
        storage: "User-hosted Postgres + PGSync or logical replication, paired with a self-hosted Trillion computer"
        when: "You want Postgres query power synced across machines you control"

  - id: path-3-always-on-cloud
    label: "Path 3 — Always-On Cloud (User-Owned Account)"
    best_for: "24/7 background tasks, schedules, webhooks, and multi-surface access on YOUR OWN billing"
    recipes:
      - provider: "Elestio"
        role: "Managed Linux VPS + Postgres/Docker on your account"
        trillion_sandbox: "Linux Landlock (x86_64/aarch64-unknown-linux-gnu)"
      - provider: "Supabase"
        role: "User-owned Postgres + Auth + S3-compatible object storage"
        connection: "Standard PostgreSQL connection URI (psql / TLS)"
      - provider: "Neon / Any Managed Postgres"
        role: "Serverless or dedicated PostgreSQL"
        connection: "Standard PostgreSQL connection URI (psql / TLS)"
      - provider: "Fly.io"
        role: "Always-on Linux Firecracker microVMs + LiteFS or Postgres volumes"
        trillion_sandbox: "Linux Landlock"
      - provider: "Railway"
        role: "Containerized Linux worker + managed Postgres/volumes"
        trillion_sandbox: "Linux Landlock"
      - provider: "Vercel / Netlify"
        role: "Optional web UI / webhook front-end calling your own Postgres or self-hosted runtime"
        note: "Stateless web layer only — pair with Postgres/Turso/Fly/VPS for persistent runtime state"
      - provider: "Any Linux VPS (Hetzner, DigitalOcean, Linode, Vultr, bare metal)"
        role: "Full-control Linux host running trillion-rust (Landlock) + SQLite or Postgres + S3/B2/R2/local files"
        trillion_sandbox: "Linux Landlock"
```

> **Zero hosting burden guarantee:** Neither `ethös` nor Trillion X hosts your data, holds your keys, or bills you for any of the paths above. Every account, database, and computer belongs strictly to the user.

---

## Step 3 — Install `xdive` (Voice + Screen Agent + MCP Bridge)

**Prerequisites (macOS):** macOS 14+ on Apple Silicon, Command Line Tools (`xcode-select --install`, no full Xcode needed), and Python 3.11+ (Python 3.12 or 3.13 recommended for on-device speech wheels) or [`uv`](https://docs.astral.sh/uv/).

### 3A. Build and Install From Source (Recommended for Steward AIs)

```bash
git clone https://github.com/Trillion-X/xdive.git
cd xdive
make app          # builds .venv Python brain (with local-stt on Py 3.12–3.13) + stable-signed app/build/xdive.app
make open         # opens app/build/xdive.app
```

Alternative verified build targets (all in `Makefile` / `scripts/install.sh`):

```bash
make app-debug    # faster debug Swift build (still stable-signed)
make app-adhoc    # ad-hoc signed build (macOS resets permissions after each rebuild)
make brain-only   # Python .venv brain only, skips Swift app (scripts/install.sh --brain)
scripts/install.sh --open   # build and open app/build/xdive.app in one command
```

Manual Python virtual environment (if not using `make`):

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -e ".[dev,voice]"      # add ,local-stt on Python 3.12–3.13 for on-device STT
```

### 3B. Human-Only Step — Grant macOS Permissions to `xdive.app`

An AI agent cannot grant macOS privacy permissions. Ask the user to grant these **to `xdive.app` itself** (granting them to Terminal, Cursor, or VS Code does **not** grant them to `xdive.app`):

1. **System Settings → Privacy & Security → Screen & System Audio Recording** → enable **xdive** → click **Quit & Reopen**.
2. **System Settings → Privacy & Security → Accessibility** → enable **xdive**.
3. **System Settings → Privacy & Security → Microphone** → enable **xdive** (if using voice).
4. **System Settings → Privacy & Security → Input Monitoring** → enable **xdive** (only if `make doctor` reports it is needed).

### 3C. Configure Models & Environment (Zero Keys on Disk)

Keys are read from environment variables at call time (or stored in the user's macOS login Keychain via `xdive.app` Settings) and never written to disk by `xdive`. Copy `.env.example` as a reference and export only what you use:

- Planner / provider keys: `OPENROUTER_API_KEY`, `ANTHROPIC_API_KEY` (or `CLAUDE_API_KEY`), `OPENAI_API_KEY`, `GEMINI_API_KEY` (or `GOOGLE_API_KEY`), `DEEPSEEK_API_KEY`, `AI_GATEWAY_API_KEY`, `OPENAI_COMPATIBLE_API_KEY`, `TYPESAFE_API_KEY`, `DEEPGRAM_API_KEY`.
- Local LLM servers (no key required): `ollama:<model>` (`http://localhost:11434/v1`), `lmstudio:<model>` (`http://localhost:1234/v1`), `vllm:<model>` (`http://localhost:8000/v1`), or offline `fake:demo`.
- Optional config file: `~/.config/xdive/config.toml` (or `./xdive.toml`). Environment overrides use the `XDIVE_*` prefix (`XDIVE_PROVIDER`, `XDIVE_DECIDER`, `XDIVE_STT`, `XDIVE_STT_LANGUAGE`, `XDIVE_PORT`).

Browse public model catalogs without sending any key:

```bash
.venv/bin/xdive models --provider openrouter --vision
.venv/bin/xdive models --provider vercel --vision
```

---

## Step 4 — Wire MCP Across All Installed AI Harnesses

`xdive` includes an idempotent, DATA-driven installer (`tools/route-model-calls/read-data/agent-harnesses.json`) covering **22 agent harnesses** (`claude-code`, `codex`, `antigravity`, `t3-code`, `opencode`, `pi`, `hermes`, `cursor`, `windsurf`, `claude-desktop`, `cline`, `roo-code`, `aider`, `goose`, `zed-acp`, `mastra`, `gemini-cli`, `amp`, `qwen-code`, `github-copilot-cli`, `custom-mcp`, `custom-acp`).

Preview first, then attach:

```bash
.venv/bin/xdive attach-all --dry-run --json
.venv/bin/xdive attach-all --json
```

Target specific harnesses only:

```bash
.venv/bin/xdive attach-all --harness claude-code --harness codex --json
```

Run the MCP server directly over stdio (what each harness launches):

```bash
.venv/bin/xdive mcp
```

Or expose authenticated local HTTP MCP (`127.0.0.1` only; requires a 32+ char token in `XDIVE_MCP_TOKEN`):

```bash
export XDIVE_MCP_TOKEN="$(openssl rand -hex 32)"
.venv/bin/xdive mcp --http 127.0.0.1:8766
```

**Verified MCP surface exposed to Steward AIs:**
- **Tools:** `xdive_observe`, `xdive_run_task`, `xdive_task_status`, `xdive_tasks`, `xdive_act`, `xdive_point`, `xdive_decide`, `xdive_stop`, `xdive_listen`, `xdive_set_mode`
- **Resource:** `xdive://agent` (returns `{id, name, given, kind}`)

---

## Step 5 — Wire Voice (On-Device First, Provider Optional)

### 5A. On-Device Speech-to-Text (`$0`, Audio Never Leaves Your Mac)

Available models (`xdive speech-model`): `parakeet:v3` (recommended, 670 MB), `canary:180m-flash` (580 MB), `whisper:small` (250 MB), `whisper:turbo` (1.1 GB).

```bash
.venv/bin/xdive speech-model install parakeet:v3
.venv/bin/xdive speech-model status
.venv/bin/xdive serve --stt parakeet:v3
```

### 5B. On-Device Voice-Gate Model (Speaker / Turn Gate)

Downloads the SHA-256 verified WeSpeaker ResNet34 ONNX model (`src/xdive/voice-model.json`):

```bash
.venv/bin/xdive voice-model install
.venv/bin/xdive voice-model status
```

### 5C. Alternative: Loopback `whisper.cpp` Server (`--stt whisper-local`)

If you run your own `whisper-server` on loopback (`127.0.0.1:8178`, or set `XDIVE_WHISPER_LOCAL_BASE_URL=http://127.0.0.1:PORT/v1`), verify it with:

```bash
.venv/bin/xdive doctor --stt whisper-local
```

### 5D. Optional: Local Spoken Replies & Multi-AI Voice Routing

- **Local TTS server** (`tools/voice-local-server/serve.mjs`, Node 22+, listens on `127.0.0.1:8179`):
  ```bash
  node tools/voice-local-server/serve.mjs --speech <folder-holding-speak.mjs> --rows "<command-printing-voice-rows-json>" --port 8179
  ```
- **Talk to any AI by voice** (`tools/talk-to-my-ais-by-voice/do-work/talk.mjs`):
  ```bash
  node tools/talk-to-my-ais-by-voice/do-work/talk.mjs REQUEST.json
  ```

---

## Step 6 — Install Free Trillion (`trillion-rust`, Zero Lock-In Foundation)

Trillion is the standalone, free Rust foundation for **registering, finding, and running contained tools**. It requires **no Trillion X, no Workshop, no MCP, no vault, no Postgres, no SQLite, and no account**.

**Prerequisites:** Rust toolchain (`rustup` / `cargo`). Contained execution uses macOS `sandbox-exec` (`sbpl`) on macOS and Linux `Landlock` on Linux; targets without a containment binding fail closed by design.

```bash
git clone https://github.com/Trillion-X/trillion-rust.git
cd trillion-rust
cargo build --locked --bin trillion
```

Create a minimal registrations file (`registrations.json`):

```json
[
  {
    "id": "echo",
    "job": "Return the supplied JSON input",
    "command": {
      "request_key": "example-echo",
      "executable": "/bin/cat",
      "args": [],
      "cwd": "/tmp",
      "deadline_ms": 2000,
      "max_output_bytes": 4096
    }
  }
]
```

Verify the three free CLI subcommands (`hosts/trillion/src/main.rs`):

```bash
./target/debug/trillion check registrations.json
./target/debug/trillion find registrations.json supplied input
./target/debug/trillion run registrations.json echo
```

Run the workspace verification suite:

```bash
cargo check --locked --workspace
cargo test --locked -p trillion-runtime --lib
```

---

## Step 7 — Add & Sync Tools From `tool-registry` (Cryptographic Provenance)

Tools in `xdive/tools/` are copied from a git tool registry and tracked in `tools/where-each-tool-comes-from.json` with exact commit hashes and BLAKE3 file manifests. Never hand-copy tool folders when adding tools to a project.

To copy any tool (and its transitive `needs_tools`) from a registry holding `tools-in-this-registry.json` (for example `https://github.com/Trillion-X/tool-registry.git`, `https://github.com/Trillion-X/trillion-workshop.git`, or your own git repo):

```bash
echo '{"project":".","tool":"<tool-name>","from":"<path-or-url-to-tool-registry>"}' \
  | node <path-to-tool-registry>/tools/add-a-tool-to-a-project/do-work/add.ts add "$(pwd)"
```

What this guarantees:
- Fetches the exact 40-hex commit named in `tools-in-this-registry.json`.
- Verifies every copied file against its BLAKE3 `files_blake3` manifest before writing.
- Records provenance in `where-each-tool-comes-from.json` so future updates merge cleanly in either direction.

---

## Step 8 — Path-Specific Storage & Deployment Wiring

### Path 1 — Local-Only (`$0/mo`)
- **State:** `~/.xdive/tasks.sqlite` (mode `0700`, created automatically by `xdive`) + any local SQLite database files you create for your own tools.
- **Files:** Local folders; nothing uploaded anywhere.
- **Offline dry-run (no API key):** `make demo`.
- **Brain daemon:** `xdive.app` starts its own brain on `ws://127.0.0.1:8765`, or run manually with `make brain` (`.venv/bin/python -m xdive.cli serve`).

### Path 2 — Multi-Device Sync (Pick One Open Recipe)
- **SQLite Sync (LiteFS / Turso / cr-sqlite):** Point your app/tool SQLite path at a LiteFS mount, a Turso/libSQL replica URL, or a `cr-sqlite` synced DB file. Keep `xdive`'s local ephemeral state (`~/.xdive/tasks.sqlite`) local per Mac and sync only your own user data DB.
- **Tailscale / WireGuard Mesh:** Connect your Mac and remote computer over Tailscale. Keep `xdive mcp --http 127.0.0.1:8766` bound to loopback and forward over SSH (`ssh -L 8766:127.0.0.1:8766 <your-host>`) with `XDIVE_MCP_TOKEN`.
- **Direct WebRTC P2P Shared Surface (`xdive share-surface`):**
  ```bash
  .venv/bin/xdive share-surface --host 0.0.0.0 --port 8788 --peer-acl draw --bridge
  ```
  Pass `--public-url https://your-signal-domain.example.com` if putting your own HTTPS reverse proxy in front.
- **PGSync / Self-Hosted Meeting Point:** Connect your tools to your own Postgres database via standard `DATABASE_URL` / `.pg_service.conf` (`tools/run-sql-in-my-database/do-work/with-the-held-password.py` passes passwords via environment/stdin rather than argv).

### Path 3 — Always-On Cloud (Your Own Account)
1. **Provision compute on your chosen host** (Elestio, Fly.io, Railway, or any Linux VPS).
2. **Build `trillion` for Linux** (`cargo build --locked --release --bin trillion` — automatically links Linux `Landlock` containment via `crates/computer-sandbox-landlock`).
3. **Connect your chosen database** (Supabase, Neon, Elestio Postgres, Fly Postgres/LiteFS, or local SQLite on a persistent volume) using standard connection strings stored in your host's secret manager.
4. **Optional web / webhook frontend** (Vercel, Netlify, or the same VPS): keep it thin and stateless, calling your own database or self-hosted runtime over TLS.
5. **Keep your Mac `xdive` local:** `xdive` stays on your Mac for voice, screen capture, and Accessibility; your Mac's Steward AI talks to your cloud database/runtime via standard SQL/HTTP/MCP whenever needed.

---

## Step 9 — Verify Live Health (Required Proof Before Finishing)

Run these checks and report exact results back to the user:

```bash
# 1. Offline scripted dry-run (proves xdive brain works with $0 and no API key)
make demo

# 2. Full system diagnostics (permissions, displays, key names, local LLMs, ~/.xdive/tasks.sqlite)
make doctor

# 3. Check xdive.app's own readiness file (problems array should be empty when ready)
cat ~/Library/Application\ Support/xdive/readiness.json

# 4. Verify on-device speech & voice-gate models (if installed)
.venv/bin/xdive speech-model status
.venv/bin/xdive voice-model status

# 5. Verify MCP harness registration (dry-run shows already_attached harnesses)
.venv/bin/xdive attach-all --dry-run --json

# 6. Verify active local AI sessions visible to xdive
.venv/bin/xdive actors --json

# 7. Optional: live provider ping (sends a tiny request, may incur minor provider usage)
# .venv/bin/xdive doctor --ping

# 8. Optional: run full Python + Swift test suite
# make test
```

If `trillion-rust` was installed, also run:

```bash
cd /path/to/trillion-rust
cargo test --locked -p trillion-runtime --lib
./target/debug/trillion check registrations.json
```

When every applicable check passes (or any remaining macOS TCC permission toggle is clearly named for the user), setup is complete.
