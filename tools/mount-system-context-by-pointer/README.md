# `mount-system-context-by-pointer`

Pure-Rust pointer-first system-context mounting, progressive disclosure, trust/taint boundary, and transactional harness-unification crate (`Apache-2.0`).

## Architecture & Tier-1 Permissive OSS Provenance (`Apache-2.0` / `MIT` Only)

- **OpenMausBot Core (`Apache-2.0`, strictly excluding `/enterprise`)**: Read-only `section-context` pointer discipline, non-authority framing for untrusted workspace content, symlink/secret scrubbing before indexing.
- **`vercel-labs/skills` & `getsentry/dotagents` (`MIT`)**: `.agents/skills` progressive-disclosure skill root convention (`<skill>/SKILL.md` with YAML frontmatter).
- **Free Trillion (`content-identity`, `keep-secrets-out-of-answers`, `quote-untrusted-words`, `trillion-runtime` BM25)**: `blake3:<64-hex>` Multihash identity, DATA-driven secret redaction, Unicode control/format stripping + angle-bracket escaping for untrusted text, and `<1 ms` BM25 search over indexed mounts.
- **Backwards-Compatible Upgrade of `stack_instructions.py`**: Reads `{data_dir}/stack-instructions.json` plus `XDIVE_STACK_INSTRUCTIONS_CONFIG`, `XDIVE_INSTRUCTION_FILES`, `XDIVE_SKILL_ROOTS`, and `XDIVE_DISCOVER_WORKSPACE_INSTRUCTIONS` with zero hardcoded paths.

## Key Invariants

1. **Zero closed harness enums & zero hardcoded HOME paths** — all discovery patterns, portable root tokens (`{home}`, `{workspace}`, `{xdg_config}`, `{app_support}`, `{data_dir}`), `deny_globs`, budgets, and projection codecs live in open DATA (`read-data/context-sources.json`, `read-data/projection-codecs.json`).
2. **Decide-Once Cache (0 hot-path disk reads)** — tracks strict inequality on `(dev, ino, size, mtime_sec, mtime_nsec, ctime_sec, ctime_nsec)` plus `blake3:<64-hex>` Multihash. Immune to backward clock steps and atomic-rename editors. `compiled_prefix()` serves an `Arc<CompiledPrefix>` from memory with zero syscalls, keeping `messages[0]` 100% byte-identical across turns.
3. **Hostile Safety Guards (Gates G1, G2, G5)** — opens files with `O_NONBLOCK` + immediate `fstat` regular-file verification (rejects FIFOs, `/dev/zero`, sockets, devices in `<1 ms`), caps streaming reads at `max_source_bytes`, detects symlink and `@include` cycles, enforces `deny_globs`, redacts secrets before indexing, and wraps `workspace_untrusted` mounts with `quote-untrusted-words` + `taint_sources` propagation for `ToolPolicyGate`.
4. **L101 Deterministic `ContextLineageReceipt`** — every compile emits a body-free receipt recording exact mounted/excluded paths, BLAKE3 Multihashes, dispositions, byte budgets, heading offsets, and taint sources.
5. **Opt-In Transactional Unification (`unify_plan` / `unify_apply` / `unify_rollback`)** — default mode is read-only pointer mounting. Opt-in unification verifies a CAS `plan_multihash`, persists an `fsync`ed `BackupReceipt`, respects read-only target locks, rolls back all earlier targets atomically on partial failure, and refuses to silently clobber later manual edits on rollback without `force: true`.
6. **UTF-8 Safe Truncation** — never slices across multi-byte UTF-8 character boundaries or HTML escapes.

## Test

```bash
cargo test --manifest-path do-work/rust/Cargo.toml
```
