# bootstrap-a-workspace-in-one-step

Single-source-of-truth transactional workspace bootstrapper (`trillion.bootstrap-manifest.v1`) powering all three zero-friction onboarding entries without 3-way drift:

- **Entry A (Web):** `goxdive.com/setup.md` + `DownloadModal.tsx`
- **Entry B (macOS 26 Tahoe 2-Step DMG):** Signed, Hardened-Runtime, translocation-safe pure-Swift `Copy AI Setup Prompt.app` (`<80 KB`) + benign `AI Setup Prompt.txt` (zero `.command`, `.sh`, or `.webloc` files)
- **Entry C (In-App `<12s` Express / 0-Click Handoff):** Reads atomic `~/.xdive/bootstrap-receipt.json`

## What It Does

1. **CLI Shim (`~/.local/bin/xdive`):** Atomically links `~/.local/bin/xdive` → `/Applications/xdive.app/Contents/MacOS/xdive-service` (or `~/Applications/xdive.app/Contents/MacOS/xdive-service`).
2. **Native 34-Tool Rust MCP Registration:** Patches every detected local AI harness (Claude Code, Codex, Antigravity dual-path, Claude Desktop, Cursor, OpenCode, Gemini CLI, Hermes, Pi, etc.) from `route-model-calls/read-data/agent-harnesses.json` to native `xdive-service mcp` (zero legacy Python `-m xdive.cli mcp`).
3. **Read-Only Pointer Auto-Discovery:** Discovers existing `AGENTS.md`, `CLAUDE.md`, `GEMINI.md`, `MEMORY.md`, `USER.md`, `.cursor/rules`, and skill roots using portable tokens (`{home}`, `{workspace}`, `{xdg_config}`, `{app_support}`, `{data_dir}`), rejecting symlinks/cycles, non-regular files, and secret `deny_globs` — never copying user files.
4. **Atomic Receipt & Rollback:** Writes BLAKE3-verified pre-state backups before touching any file, rolls back all-or-nothing on mid-transaction failure, writes atomic `bootstrap-receipt.json` (`0600`), and refuses to silently clobber later manual edits on `--rollback` unless `--force` is passed.

## CLI Usage

```sh
cargo test --manifest-path do-work/rust/Cargo.toml
cargo run --manifest-path do-work/rust/Cargo.toml -- --plan --json
cargo run --manifest-path do-work/rust/Cargo.toml -- --apply --json
cargo run --manifest-path do-work/rust/Cargo.toml -- --verify --json
cargo run --manifest-path do-work/rust/Cargo.toml -- --rollback --json
```
