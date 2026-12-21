# `coordinate-tools-and-turns`

Generic pure-Rust multi-step Coordinator harness (`Apache-2.0`) for Trillion projects and `xdive-daemon`.

## Architecture & Tier-1 OSS Provenance (`Apache-2.0` / `MIT` / `ISC` Only)

- **AAIF Goose `oi-kit` (`Apache-2.0`)**: Re-entrant `StateMachine` (`Step::Operation` / `Step::Inference`), `MaxStepsOperation`, `CompactionOperation`, `SteerOperation`, `ToolExecutionOperation` with concurrent `ToolCallBatch`, `ToolApproval` suspension, and `finalize_cancellation` emitting synthetic `interrupted_tool_responses`.
- **OpenMausBot Core (`Apache-2.0`, strictly excluding `/enterprise`)**: Activity-based `TurnWatchdog` (exempting turns waiting on human approval), `TurnDispatchGuard` (`RetiredTurnRegistry` 4,096 tombstones, `ProviderTurnGenerationRegistry`, `PendingTurnCancellations`, generation-token supersede), `mcp-gate` output budget trimmer (`SPILL_HINT = false`), and `tool-summary` redact-before-truncate ordering.
- **Jarhead (`MIT`)**: `narration_verdict` keeping raw tool names on timeline and plain-language outcomes on voice.
- **Free Trillion (`trillion-runtime` BM25)**: Multi-field `<1 ms` BM25 tool search over open DATA `ToolDescriptor` rows with zero closed domain tool enums.

## Key Invariants

1. **Zero closed tool enums** — all daemon, registry, MCP, and actor tools are open DATA (`read-data/daemon-tools.json`).
2. **Two-tier hydration** — byte-identical `messages[0]` + Tier-0 core pack preserves `<55 ms` warm KV-cached TTFT on local Splash `:8181`, while `catalog__search` + `catalog__hydrate` discover all other tools in `<1 ms`.
3. **Zero-bypass policy gate** — every tool invocation evaluates `ToolPolicyGate` (`libaction_gate.dylib`) monotonically (`off > ask > auto`) before execution.
4. **Guaranteed terminal event** — `TurnTerminalGuard` guarantees `turn.completed`, `turn.cancelled`, or `turn.failed` on every exit path (never stuck on `"Thinking..."`).
5. **Anti-hallucination verification** — actions are only counted as completed when backed by verified tool receipts with `ok: true`.
6. **Unified voice + typed memory & verified `[Speaker]` identity** — shared sliding-window + compacted conversation history across both modalities, with verified speaker identity injected on every turn.

## Test

```bash
cargo test --manifest-path do-work/rust/Cargo.toml
```
