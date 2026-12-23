"""V50 tests: generic infinite-cursor algebra (1,024+ cursors, open actor kinds, native Rust dylib),
multi-computer BLAKE3 sync with tamper rejection, legacy SQLite schema migration, and live
Swift `agent-cursor` multi-cursor-per-actor + batch rendering bridge."""

from __future__ import annotations

import json
import sqlite3
import subprocess
import sys
import time
from pathlib import Path

import pytest

XDIVE_ROOT = Path(__file__).resolve().parents[1]
CURSOR_DO_WORK = XDIVE_ROOT / "tools" / "share-cursors-between-people-and-computers" / "do-work"
AGENT_CURSOR_BIN = XDIVE_ROOT / "tools" / "agent-cursor" / "build" / "agent-cursor"
if str(CURSOR_DO_WORK) not in sys.path:
    sys.path.insert(0, str(CURSOR_DO_WORK))

import _rust_bridge  # noqa: E402
import rows  # noqa: E402
import sync  # noqa: E402


def test_open_actor_kinds_and_legacy_sqlite_migration(tmp_path: Path):
    db_path = tmp_path / "legacy-cursors.sqlite"
    # Create a legacy DB with the old closed CHECK constraint
    legacy = sqlite3.connect(db_path)
    legacy.execute(
        """
        CREATE TABLE cursor_rows (
          id TEXT PRIMARY KEY,
          actor TEXT NOT NULL,
          actor_kind TEXT NOT NULL CHECK (actor_kind IN ('person', 'ai')),
          source TEXT NOT NULL,
          computer TEXT NOT NULL,
          mode TEXT NOT NULL CHECK (mode IN ('virtual', 'system')),
          x REAL, y REAL, colour TEXT NOT NULL, label TEXT NOT NULL,
          pinched INTEGER NOT NULL DEFAULT 0, clicks INTEGER NOT NULL DEFAULT 0,
          held_by TEXT, updated_at REAL NOT NULL
        )
        """
    )
    legacy.execute(
        "INSERT INTO cursor_rows VALUES ('p:1','jibran','person','camera','mac-1','virtual',100,200,'#E8590C','you',0,0,NULL,?)",
        (time.time(),),
    )
    legacy.commit()
    legacy.close()

    # Opening via rows.open_store migrates transparently without losing existing rows
    conn = rows.open_store(db_path)
    try:
        rows.put_many(
            conn,
            [
                rows.actor_row("bandit", "raccoon", 333.0, 444.0, cursor_id="raccoon:bandit:paw-1", mode="overlay"),
                rows.actor_row("cron-bot", "script", 500.0, 600.0, cursor_id="script:cron:1", mode="virtual"),
            ],
        )
        all_rows = rows.read(conn)
        kinds = {r["actor_kind"] for r in all_rows}
        assert {"person", "raccoon", "script"} <= kinds
    finally:
        conn.close()


def test_infinite_cursor_algebra_1024_cursors_native_rust(tmp_path: Path):
    assert _rust_bridge.is_loaded() is True, "native libspace_layer_engine.dylib must be loaded"
    conn = rows.open_store(tmp_path / "infinite.sqlite")
    try:
        kinds = ["person", "ai", "script", "raccoon", "finger"]
        batch = []
        # 10 fingertips for one person + 1,014 additional actors across 16 computers = 1,024 cursors
        for f in range(10):
            batch.append(
                rows.actor_row(
                    "jibran",
                    "person",
                    100.0 + f * 25.0,
                    200.0 + f * 10.0,
                    cursor_id=f"jibran:finger-{f}",
                    source="camera",
                    computer="mac-local",
                    label=f"jibran f{f}",
                )
            )
        for i in range(1014):
            kind = kinds[i % len(kinds)]
            actor = f"{kind}-{i // 8}"
            comp = f"node-{i % 16}"
            batch.append(
                rows.actor_row(
                    actor,
                    kind,
                    float((i * 17) % 1920),
                    float((i * 29) % 1080),
                    cursor_id=f"{comp}|{actor}:ptr-{i}",
                    computer=comp,
                )
            )
        rows.put_many(conn, batch)

        t0 = time.perf_counter()
        alg = rows.evaluate_algebra(conn, local_computer="mac-local")
        eval_ms = (time.perf_counter() - t0) * 1000.0

        assert alg["ok"] is True
        assert alg["live_count"] == 1024
        assert alg["stale_count"] == 0
        assert alg["actor_counts"]["jibran"] == 10
        assert len(alg["computer_counts"]) == 17  # mac-local + 16 remote nodes
        assert alg["newest_local_person_id"] is not None
        assert alg["newest_local_person_id"].startswith("jibran:finger-")
        assert len(alg["resolved_colours"]) == 1024
        assert len(set(alg["resolved_colours"].values())) >= 900
        assert eval_ms < 250.0, f"1024-cursor algebra took {eval_ms:.1f}ms"
    finally:
        conn.close()


def test_multi_computer_blake3_sync_and_tamper_refusal(tmp_path: Path):
    outbox = tmp_path / "outbox"
    conn_a = rows.open_store(tmp_path / "mac-a.sqlite")
    conn_b = rows.open_store(tmp_path / "mac-b.sqlite")
    conn_c = rows.open_store(tmp_path / "mac-c.sqlite")
    try:
        # Computer A: 10 fingertips + 5 AIs + 5 raccoons = 20 cursors
        rows_a = (
            [
                rows.actor_row("jibran", "person", 10.0 * i, 20.0 * i, cursor_id=f"finger:{i}", computer="mac-a")
                for i in range(10)
            ]
            + [
                rows.actor_row(f"ai-{i}", "ai", 300.0 + i, 400.0, cursor_id=f"ai:{i}", computer="mac-a")
                for i in range(5)
            ]
            + [
                rows.actor_row(f"raccoon-{i}", "raccoon", 500.0 + i, 600.0, cursor_id=f"raccoon:{i}", computer="mac-a")
                for i in range(5)
            ]
        )
        rows.put_many(conn_a, rows_a)

        # Computer B: 10 cursors
        rows_b = [
            rows.actor_row("brian", "person", 50.0 * i, 80.0, cursor_id=f"finger:{i}", computer="mac-b")
            for i in range(10)
        ]
        rows.put_many(conn_b, rows_b)

        sent_a = sync.send_computer(conn_a, outbox, "mac-a")
        sent_b = sync.send_computer(conn_b, outbox, "mac-b")
        assert sent_a["rows"] == 20
        assert sent_b["rows"] == 10
        assert sent_a["identity"].startswith("1f:")

        # Computer C receives both without ID collision (even though both had `finger:0`..`finger:9`!)
        rec = sync.receive_all(conn_c, outbox)
        assert len(rec) == 2
        assert sum(r["rows"] for r in rec) == 30
        all_c = rows.read(conn_c)
        assert len(all_c) == 30
        assert any(r["id"] == "mac-a|finger:0" for r in all_c)
        assert any(r["id"] == "mac-b|finger:0" for r in all_c)

        # Tampering with outbox bytes must fail closed with ValueError
        blob = outbox / sent_a["identity"]
        blob.write_bytes(blob.read_bytes() + b" ")
        with pytest.raises(ValueError, match="do not hash to that identity"):
            sync.receive(conn_c, outbox, sent_a["name"])
    finally:
        conn_a.close()
        conn_b.close()
        conn_c.close()


def test_overlay_ops_and_compiled_agent_cursor_multi_cursor_batch(tmp_path: Path):
    conn = rows.open_store(tmp_path / "overlay.sqlite")
    try:
        # 10 fingertips for one actor + 30 AI/raccoon cursors = 40 concurrent cursors
        sample = [
            rows.actor_row(
                "jibran", "person", 120.0 + i * 25.0, 220.0 + i * 15.0, cursor_id=f"jibran:f{i}", computer="mac-a"
            )
            for i in range(10)
        ] + [
            rows.actor_row(
                f"agent-{i}",
                "ai" if i % 2 == 0 else "raccoon",
                400.0 + i * 12.0,
                300.0 + i * 8.0,
                cursor_id=f"c:{i}",
                computer="mac-b",
            )
            for i in range(30)
        ]
        rows.put_many(conn, sample)
        ops = rows.to_overlay_ops(conn, live_only=True, as_batch=True)
        assert len(ops) == 1 and ops[0]["op"] == "batch"
        assert len(ops[0]["rows"]) == 40
        assert len({r["id"] for r in ops[0]["rows"]}) == 40

        assert AGENT_CURSOR_BIN.is_file(), f"missing compiled binary: {AGENT_CURSOR_BIN}"
        proc = subprocess.Popen(
            [str(AGENT_CURSOR_BIN)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            ready = proc.stdout.readline().strip()
            assert ready == "ready"
            assert proc.stdin is not None
            proc.stdin.write(json.dumps(ops[0]) + "\n")
            proc.stdin.write(json.dumps({"op": "visibility", "mode": "hide", "actors": ["jibran"]}) + "\n")
            proc.stdin.write(json.dumps({"op": "visibility", "mode": "all"}) + "\n")
            proc.stdin.write(json.dumps({"op": "hide", "id": "jibran:f0", "agent": "jibran"}) + "\n")
            proc.stdin.flush()
            time.sleep(0.15)
            proc.stdin.close()
            rc = proc.wait(timeout=5.0)
            stderr = proc.stderr.read() if proc.stderr else ""
            assert rc == 0, f"agent-cursor exited {rc}: {stderr}"
            assert stderr.strip() == "", f"unexpected agent-cursor stderr: {stderr}"
        finally:
            if proc.poll() is None:
                proc.kill()
    finally:
        conn.close()
