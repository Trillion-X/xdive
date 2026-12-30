# xdive: one-word entry points. Everything stays inside this folder (.tools, app/build).

.PHONY: app app-debug app-adhoc forget-signing open brain doctor dmg dmg-check test test-python test-swift clean help

help:
	@echo "make app         xdive.app with its service inside (scripts/install.sh), signed with a"
	@echo "                 stable identity so rebuilds keep macOS permissions (the build says which)"
	@echo "make app-debug   same, with a faster debug build of the app"
	@echo "make app-adhoc   same as make app, ad-hoc signed (permissions drop on each rebuild)"
	@echo "make forget-signing  delete the local signing identity make app created (its own keychain)"
	@echo "make open        open app/build/xdive.app"
	@echo "make doctor      say whether xdive runs and which permissions it has"
	@echo "make brain       run the service by hand on 127.0.0.1:8765 (the app starts one by itself)"
	@echo "make dmg         dist/xdive.dmg with the brain inside (scripts/build_dmg.sh)"
	@echo "make dmg-check   mount it and prove the app runs its bundled brain (scripts/check_dmg.sh)"
	@echo "make test        Python tests and Swift tests"
	@echo "make test-rust   the service's tests"
	@echo "make ci          the merge gate: lint, schema, Python tests, Swift, security (what CI runs)"
	@echo "make fmt         format Python (ruff) and apply safe lint fixes"
	@echo "make clean       remove build output"

app:
	XDIVE_SIGNING=stable scripts/install.sh

app-debug:
	XDIVE_SIGNING=stable scripts/install.sh --debug

app-adhoc:
	XDIVE_SIGNING=adhoc scripts/install.sh

# Removes only what app/scripts/local-identity.sh made. macOS then asks for
# the permissions again after the next build.
forget-signing:
	. app/scripts/local-identity.sh && forget_local_identity
	@echo "Removed the local signing identity. The next make app creates a new one, or use make app-adhoc."

open:
	open app/build/xdive.app

brain:
	app/build/xdive.app/Contents/MacOS/xdive-service serve --port 8765

# The app writes readiness.json: each permission, and a plain line for each problem.
doctor:
	@curl -fsS -m 5 -o /dev/null http://127.0.0.1:8765/health && echo "xdive is running." || { echo "xdive is not running. Start it with: make open"; exit 1; }
	@cat "$(HOME)/Library/Application Support/xdive/readiness.json"

dmg:
	scripts/build_dmg.sh

dmg-check:
	scripts/check_dmg.sh

test: test-python test-swift

test-python: ci-python

test-swift:
	app/scripts/test.sh

clean:
	rm -rf .tools/venv app/build app/.build build/dmg dist

.PHONY: test-rust
test-rust: ci-service

# ---------------------------------------------------------------- CI gate (CONTRIBUTING.md: The merge gate)
# `make ci` runs what CI runs, in this order, and stops at the first problem.
# Each CI job runs one of the ci-* targets below.
# Tools are pinned and checksum-verified into .tools/ by scripts/ci/tools.sh.
TOOLS_BIN := .tools/bin
TPY := .tools/venv/bin
# Own temp folder: the shared system one is cleaned up by other pytest runs on
# the same machine, which fails tests at setup.
PYTEST_ARGS := -p no:cacheprovider --basetemp .scratch/pytest-tmp
# These scans only use the standard library. Prefer an existing project
# interpreter, or the Python 3.11+ selected by the standalone CI job.
GATE_PY = $(firstword $(wildcard $(TPY)/python) python3)
LEAK_SCAN = $(GATE_PY) scripts/ci/gate.py leaks

.PHONY: ci tools fmt ci-lint ci-style ci-schema ci-python ci-service ci-swift ci-swift-lint ci-security ci-secrets ci-deps ci-workflows ci-leaks ci-conflicts

ci: ci-lint ci-schema ci-python ci-service ci-swift ci-security
	@echo "make ci: PASS"

CI_TOOLS := tools-python tools-gitleaks tools-actionlint tools-cargo-deny
.PHONY: $(CI_TOOLS)
tools: $(CI_TOOLS)

$(CI_TOOLS):
	@scripts/ci/tools.sh $(@:tools-%=%)

fmt: tools-python
	$(TPY)/ruff check --fix .
	$(TPY)/ruff format .

# Lint: ruff (rules in pyproject.toml) and ruff format.
ci-lint: ci-style

ci-style: tools-python
	$(TPY)/ruff check .
	$(TPY)/ruff format --check .

# The protocol schema is valid JSON Schema, every example in it validates, and
# the Swift client agrees with it (tests/test_protocol_spec.py).
ci-schema: tools-python
	@mkdir -p .scratch  # --basetemp's parent: a fresh checkout has no .scratch yet
	$(TPY)/python -m pytest $(PYTEST_ARGS) tests/test_protocol_spec.py

ci-python: tools-python
	@mkdir -p .scratch
	$(TPY)/python -m pytest $(PYTEST_ARGS)

# The service's own tests, with the engines it loads. What needs macOS or a model says so beside its test.
ci-service:
	scripts/build_native_engines.sh --for-tests
	cd crates/xdive-service && cargo test --locked --no-fail-fast

# A bare @State attribute fails to build with the macOS 27 SDK under Command
# Line Tools (it is a macro there whose plugin ships only with Xcode, #386).
# Views use @ViewState (app/Sources/*/ViewState.swift) instead. Catches
# @State, @SwiftUI.State and @State<...>; comment lines are skipped.
ci-swift-lint:
	@if grep -rnE '@(SwiftUI\.)?State([^A-Za-z0-9_]|$$)' app/Sources app/Tests | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//'; then \
		echo "bare @State found: use @ViewState instead (#386)"; exit 1; fi

ci-swift: ci-swift-lint
	@if [ "$$(uname -s)" = Darwin ]; then \
		python3 app/scripts/make_icon.py --check && swift build --package-path app && app/scripts/test.sh; \
	else echo "swift: macOS only, skipped on $$(uname -s)"; fi

ci-security: ci-secrets ci-deps ci-workflows ci-leaks ci-conflicts

# Secrets anywhere in the git history (.gitleaksignore lists the reviewed false positives).
ci-secrets: tools-gitleaks
	$(TOOLS_BIN)/gitleaks detect --source . --no-banner --redact --exit-code 1

# Known vulnerabilities: the CI tools' lock, then the Rust service's RustSec
# advisories, licenses and sources with cargo-deny (scripts/ci/deny.toml; the
# crate is crates/xdive-service).
ci-deps: tools-python tools-cargo-deny
	$(TPY)/pip-audit --strict --progress-spinner off --require-hashes --disable-pip -r scripts/ci/requirements-tools.txt
	$(TOOLS_BIN)/cargo-deny --manifest-path crates/xdive-service/Cargo.toml --config scripts/ci/deny.toml --locked check

# Workflows: actionlint, zizmor, and our policy (no pull_request_target,
# actions pinned by commit, read-only token by default, a timeout on every
# job, no continue-on-error).
ci-workflows: tools-python tools-actionlint
	@sh scripts/ci/test_tools.sh
	$(TOOLS_BIN)/actionlint
	$(TPY)/zizmor --no-progress --min-severity low .github
	$(TPY)/python scripts/ci/gate.py workflows

ci-leaks:
	$(LEAK_SCAN)

# Merge conflict markers in any tracked text file, docs/ included (stdlib only).
ci-conflicts:
	$(GATE_PY) scripts/ci/gate.py conflicts
