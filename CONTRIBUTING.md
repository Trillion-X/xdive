# Contributing

Thanks for helping. A few rules keep this project safe to run on people's machines.

## Setup

```bash
make tools        # the pinned check tools, into .tools/
make app          # builds xdive.app
make test         # Python and Swift tests; make test-rust runs the service's
```

Use synthetic frames in tests, and bind local test servers to loopback only.

## The merge gate: `make ci`

Nothing merges unless `make ci` passes. CI runs the same targets, one job per
part, on every pull request (macOS and Linux). It stops at the first problem:

| Part | Target | What it checks |
| --- | --- | --- |
| Lint | `make ci-lint` | `ruff check`, `ruff format --check` |
| Schema | `make ci-schema` | the protocol schema is valid, its examples validate, the Swift client agrees with it |
| Python | `make ci-python` | the tests of the build scripts and tools |
| Service | `make ci-service` | the engines are built, then `cargo test` of the service runs (CI does it on Linux) |
| Swift | `make ci-swift` | `swift build` and `swift test` (macOS only) |
| Security | `make ci-security` | gitleaks on the full history; pip-audit on the check tools' lock; cargo-deny (advisories, licenses, crates.io only); actionlint, zizmor and the workflow policy; the leak scan |

`make fmt` formats Python and applies the safe lint fixes. The tools are
pinned and checksum-verified into `.tools/` by `scripts/ci/tools.sh`
(`make tools`).

Run `make tools` to install the full set. Individual CI targets install only
their required binaries and share the same pinned Python tools environment
when needed. The standalone `make ci-leaks` and `make ci-conflicts` scans
use an existing project interpreter or Python 3.11+ on the path.
`make ci-workflows` checks the tool selection. To run just that check
offline, use `sh scripts/ci/test_tools.sh`.

Workflow policy (checked by `make ci-workflows`): no `pull_request_target`,
every action pinned by full commit SHA, a read-only token by default, a
timeout on every job, no `continue-on-error`.


## How we review contributions

Freefall can see your screen and act in your apps, and many people send
changes, so every change goes through the same steps:

- **Read by the maintainer.** Every change is reviewed by the maintainer
  before it lands (`.github/CODEOWNERS`).
- **Outside pull requests are ported, not merged as they are** (since 15
  December 2026; the first 16 were merged directly). When we take a change
  from an outside pull request, we write it into our own tree with its
  tests, name the pull request in the commit and add its author as a
  co-author (`Co-authored-by`), so you keep the credit.
- **The merge gate.** `make ci` must pass: lint, every test (offline, no
  real screen or input), and the security checks above (secret scan on the
  full history, known-vulnerability audit of every pinned dependency,
  license and source checks, workflow policy).
- **The safety gate holds.** It asks before sending a
  message or email, deleting, purchases and payments, and entering
  credentials. No answer within 60 s means no, a client with no screen
  answers no unless told otherwise, and Space or Return asks when Freefall
  cannot tell what it would press. Quitting an app or closing a window or
  tab asks even with confirmations off. Details: [SECURITY.md](SECURITY.md).

## Rules

1. **Tests stay offline.** No network, no real screen injection. Use fakes and synthetic frames.
2. **Dry-run stays the default.** Anything that injects input must go through the safety gate and the kill switch.
3. **No vendor SDKs.** Call providers over plain HTTP, and never put keys in errors.
4. **No remote telemetry or analytics,** ever. Local JSONL only.
5. **Pin exact versions** for any new dependency and explain why it is needed.
6. **No secrets in code, tests, fixtures or git history.**

## Style

Python 3.11+, type hints, small modules, plain docstrings that say why. Run `make ci` before sending a change.
