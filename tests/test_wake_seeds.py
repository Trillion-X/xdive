"""Unit tests for wake.seeds_block(): PATH augmentation, bundled tools_root, direct vault+psql fallback, and error reporting."""

from __future__ import annotations

import json
import os
import stat
import sys
from pathlib import Path

from xdive.server import wake


def _make_executable(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)
    return path


def test_seeds_block_augments_path_with_search_path_for_gui_launches(monkeypatch, tmp_path):
    """Bundled macOS .app launches inherit minimal PATH=/usr/bin:/bin; seeds_block must append search_path."""
    bin_dir = tmp_path / "custom-bin"
    bin_dir.mkdir()
    fake_script = tmp_path / "read-the-newest-seeds-about-a-subject" / "do-work" / "read-seeds.py"
    fake_script.parent.mkdir(parents=True)
    fake_script.write_text(
        "import json, os; print(json.dumps({'block': 'PATH=' + os.environ.get('PATH', '')}))\n",
        encoding="utf-8",
    )

    rules = dict(wake.RULES)
    rules["search_path"] = [str(bin_dir)]
    monkeypatch.setattr(wake, "RULES", rules)
    monkeypatch.setattr(wake.tools_root, "root", lambda: tmp_path)
    monkeypatch.setenv("PATH", "/usr/bin:/bin")
    monkeypatch.delenv("XDIVE_SEEDS_READER", raising=False)

    out = wake.seeds_block("check deployment status")
    assert out.startswith("PATH=")
    path_entries = out[len("PATH=") :].split(os.pathsep)
    assert str(bin_dir) in path_entries
    assert "/usr/bin" in path_entries


def test_seeds_block_falls_back_to_direct_vault_psql_when_primary_fails(monkeypatch, tmp_path):
    """When primary read-seeds.py fails (e.g. trillion not signed in), direct vault+psql fallback returns real brief block."""
    # Failing primary reader mimicking trillion exit 3 -> RuntimeError -> CalledProcessError
    fake_reader = tmp_path / "read-the-newest-seeds-about-a-subject" / "do-work" / "read-seeds.py"
    fake_reader.parent.mkdir(parents=True)
    fake_reader.write_text(
        "import sys; sys.stderr.write('You are not signed in to Trillion.\\n'); raise SystemExit(1)\n",
        encoding="utf-8",
    )

    # Copy real seed_citations.py into tmp tools_root so fallback exercises real citation/filtering rules
    real_citations = (
        Path(__file__).resolve().parents[1]
        / "tools"
        / "read-the-newest-seeds-about-a-subject"
        / "read-data"
        / "seed_citations.py"
    )
    dst_citations = tmp_path / "read-the-newest-seeds-about-a-subject" / "read-data" / "seed_citations.py"
    dst_citations.parent.mkdir(parents=True, exist_ok=True)
    dst_citations.write_text(real_citations.read_text(encoding="utf-8"), encoding="utf-8")

    # Stub vault_reader (writes a fake postgres URL to stdout), password_wrapper (verifies stdin and launches psql), and psql
    vault_reader = _make_executable(
        tmp_path / "read-a-held-value.sh",
        "#!/bin/sh\nprintf 'postgresql://u:supersecret@localhost/db\\n'\n",
    )
    argv_log = tmp_path / "psql_argv.json"
    fake_psql = _make_executable(
        tmp_path / "bin" / "psql",
        f"#!{sys.executable}\n"
        "import json, os, sys\n"
        f"open({str(argv_log)!r}, 'w').write(json.dumps({{'argv': sys.argv[1:], 'has_pgpassword': bool(os.environ.get('PGPASSWORD'))}}))\n"
        "rows = [{'id': 'seed:123', 'words': 'Voice wake decision stands', 'his_words': None, 'at': '2026-12-19T18:00:00Z', 'came_from': {}}]\n"
        "print(json.dumps(rows))\n",
    )
    password_wrapper = tmp_path / "with-the-held-password.py"
    password_wrapper.write_text(
        "import os, sys, urllib.parse\n"
        "u = urllib.parse.urlsplit(sys.stdin.read().strip())\n"
        "env = {**os.environ, 'PGPASSWORD': u.password or ''}\n"
        "os.execvpe(sys.argv[1], sys.argv[1:], env)\n",
        encoding="utf-8",
    )

    rules = json.loads(json.dumps(wake.RULES))
    rules["search_path"] = [str(fake_psql.parent)]
    rules["seeds"]["direct_fallback"] = {
        "database": "test_db",
        "connection_secret": "test_db-connection",
        "vault_reader": str(vault_reader),
        "password_wrapper": str(password_wrapper),
        "citations_module": "tools/read-the-newest-seeds-about-a-subject/read-data/seed_citations.py",
    }
    monkeypatch.setattr(wake, "RULES", rules)
    monkeypatch.setattr(wake.tools_root, "root", lambda: tmp_path)
    monkeypatch.setenv("PATH", "/usr/bin:/bin")
    monkeypatch.delenv("XDIVE_SEEDS_READER", raising=False)

    block = wake.seeds_block("voice wake decision")
    assert block.startswith("Newest shared seeds about this line (1 rows, newest first")
    assert "seed:123" in block
    assert "Voice wake decision stands" in block
    assert "SEEDS-READ:" in block

    logged = json.loads(argv_log.read_text(encoding="utf-8"))
    assert logged["has_pgpassword"] is True
    assert all("supersecret" not in arg for arg in logged["argv"])


def test_seeds_block_reports_concise_stderr_when_all_paths_fail(monkeypatch, tmp_path):
    """If primary fails and no fallback is available, surface the concise stderr line instead of bare CalledProcessError."""
    failing = tmp_path / "fail_reader.py"
    failing.write_text(
        "import sys; sys.stderr.write('Traceback...\\nRuntimeError: trillion sign-in missing\\n'); raise SystemExit(1)\n",
        encoding="utf-8",
    )
    monkeypatch.setenv("XDIVE_SEEDS_READER", str(failing))

    out = wake.seeds_block("hello world")
    assert out.startswith(
        "The shared seeds could not be read just now (CalledProcessError: RuntimeError: trillion sign-in missing)."
    )
    assert out.endswith("Say that in your reply before you act.")


def test_direct_fallback_handles_stopword_only_utterance_without_spawning_psql(monkeypatch, tmp_path):
    real_citations = (
        Path(__file__).resolve().parents[1]
        / "tools"
        / "read-the-newest-seeds-about-a-subject"
        / "read-data"
        / "seed_citations.py"
    )
    dst_citations = tmp_path / "read-the-newest-seeds-about-a-subject" / "read-data" / "seed_citations.py"
    dst_citations.parent.mkdir(parents=True, exist_ok=True)
    dst_citations.write_text(real_citations.read_text(encoding="utf-8"), encoding="utf-8")

    # Touch dummy files so existence checks pass; psql would fail if actually invoked
    vault_reader = _make_executable(tmp_path / "vault.sh", "#!/bin/sh\nexit 99\n")
    password_wrapper = _make_executable(tmp_path / "wrap.py", "#!/usr/bin/env python3\nraise SystemExit(99)\n")
    fake_psql = _make_executable(tmp_path / "bin" / "psql", "#!/bin/sh\nexit 99\n")

    monkeypatch.setattr(wake.tools_root, "root", lambda: tmp_path)
    seeds = {
        "limit": 20,
        "timeout_s": 10,
        "direct_fallback": {
            "database": "test_db",
            "vault_reader": str(vault_reader),
            "password_wrapper": str(password_wrapper),
            "citations_module": "tools/read-the-newest-seeds-about-a-subject/read-data/seed_citations.py",
        },
    }
    block = wake._read_seeds_direct("hi ok yes", seeds, {"PATH": str(fake_psql.parent)})
    assert block is not None
    assert "(no seed matches this line's words)" in block


def test_wake_message_is_clean_minimal_and_skips_seeds_by_default(monkeypatch):
    """Default woken chat message must be clean & human with ZERO 20-row seed dump, ZERO SEEDS-READ boilerplate,
    and ZERO subprocess/database calls."""
    monkeypatch.delenv("XDIVE_WAKE_SEEDS", raising=False)
    monkeypatch.delenv("XDIVE_WAKE_INCLUDE_METADATA", raising=False)

    def fail_if_called(*args, **kwargs):
        raise AssertionError("seeds_block must NOT run by default in wake.message()")

    monkeypatch.setattr(wake, "seeds_block", fail_if_called)

    heard = {"text": "Please check what's on my clipboard and start an agent.", "heard_at": "2026-12-19T15:18:18-06:00"}
    out = wake.message(heard, "Neon")
    assert out == "[voice] Please check what's on my clipboard and start an agent."
    assert "Newest shared seeds" not in out
    assert "SEEDS-READ:" not in out


def test_wake_message_optional_metadata_and_opt_in_compact_or_reference_seeds(monkeypatch):
    """Optional lightweight timestamp metadata and explicit opt-in seeds (compact/reference) stay concise."""
    monkeypatch.setenv("XDIVE_WAKE_INCLUDE_METADATA", "1")
    monkeypatch.delenv("XDIVE_WAKE_SEEDS", raising=False)
    heard = {"text": "Check the tests", "heard_at": "2026-12-19T15:18:18-06:00"}
    assert wake.message(heard, "Neon") == "[voice · 15:18:18] Check the tests"

    # Opt-in via profile with compact mode trims to compact limit and omits SEEDS-READ boilerplate!
    monkeypatch.delenv("XDIVE_WAKE_INCLUDE_METADATA", raising=False)
    fake_rows = "\n".join(f"- seed:{i} | Dec 19 | Row content {i}" for i in range(1, 21))
    fake_block = (
        "Newest shared seeds about this line (20 rows, newest first; the person's own words):\n"
        + fake_rows
        + '\nBefore you state what was decided or what state something is in, read these rows. End your reply with one line exactly: SEEDS-READ: {"subject": "tests"}'
    )
    monkeypatch.setattr(wake, "seeds_block", lambda *a, **kw: fake_block)

    out_compact = wake.message(heard, "Neon", profile={"wake": {"seeds_enabled": True}})
    assert out_compact.startswith("[voice] Check the tests\n\n")
    assert "SEEDS-READ:" not in out_compact
    row_lines = [ln for ln in out_compact.splitlines() if ln.startswith("- seed:")]
    assert len(row_lines) == 5

    # Reference mode appends a single tool pointer line instead of rows
    rules = json.loads(json.dumps(wake.RULES))
    rules["seeds"]["enabled"] = True
    rules["seeds"]["mode"] = "reference"
    monkeypatch.setattr(wake, "RULES", rules)
    out_ref = wake.message(heard, "Neon")
    assert "read-the-newest-seeds-about-a-subject" in out_ref
    assert "SEEDS-READ:" not in out_ref
