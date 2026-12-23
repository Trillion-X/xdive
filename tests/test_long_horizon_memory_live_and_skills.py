"""Tests for Disconnects #2, #3, and #5:
- 3-Tier Long-Horizon Memory (Hot Ring + Warm SQLite FTS5 + Cold public.seeds)
- Real compact screen-state summaries (never content-free 'display 0 changed')
- DATA-driven stack instructions & skills progressive-disclosure loader with mtime cache
- DATA voice_transport_mode + decoupling local STT (parakeet:v3) into cascaded_duplex with EarlybirdStream
- Full-duplex LiveAgent native orchestration + memory + skill tools
"""

from __future__ import annotations

import array
import asyncio
import json
import os
import struct
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from xdive.config import Config, ConfigError, load_config
from xdive.live import TOOLS, LiveAgent
from xdive.live.base import LiveEvent
from xdive.live.fake import FakeLiveBackend
from xdive.server.session import LiveStartError, Session

from voice_turn.server.conversation import Conversation
from voice_turn.server.memory_store import MemoryStore, format_screen_summary
from voice_turn.server.stack_instructions import StackInstructionsLoader


def _iso_ago(
    *, minutes: float = 0, hours: float = 0, days: float = 0, base: datetime | None = None
) -> tuple[str, float]:
    now = base or datetime.now(timezone.utc)
    dt = now - timedelta(minutes=minutes, hours=hours, days=days)
    return dt.isoformat(timespec="milliseconds"), dt.timestamp()


def _write_jsonl(path: Path, rows: list[dict]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a", encoding="utf-8") as fh:
        for row in rows:
            fh.write(json.dumps(row) + "\n")


# ---------------------------------------------------------------------------
# 1. 3-Tier Long-Horizon Memory (Hot + Warm SQLite FTS5 + Cold public.seeds)
# ---------------------------------------------------------------------------


def test_warm_fts5_recalls_40m_3h_and_5d_memories_under_5ms_offline(tmp_path):
    """Multi-day conversation/*.jsonl + step-log.jsonl + screen summaries are indexed in SQLite FTS5
    and recalled with exact timestamps in <5 ms with zero cloud calls."""
    now_dt = datetime.now(timezone.utc)
    t_5d_iso, _ = _iso_ago(days=5, base=now_dt)
    t_3h_iso, _ = _iso_ago(hours=3, base=now_dt)
    t_40m_iso, _ = _iso_ago(minutes=40, base=now_dt)

    day_5d = (now_dt - timedelta(days=5)).strftime("%Y-%m-%d")
    day_today = now_dt.strftime("%Y-%m-%d")

    _write_jsonl(
        tmp_path / "conversation" / f"{day_5d}.jsonl",
        [
            {
                "at": t_5d_iso,
                "session": f"xdive-{day_5d}",
                "speaker": "person",
                "name": "Neon",
                "how": "spoken",
                "text": "We decided to migrate billing webhooks to Stripe API version 2026-10.",
            }
        ],
    )
    _write_jsonl(
        tmp_path / "conversation" / f"{day_today}.jsonl",
        [
            {
                "at": t_3h_iso,
                "session": f"xdive-{day_today}",
                "speaker": "person",
                "name": "Carbon",
                "how": "spoken",
                "text": "Keep the Kubernetes ingress timeout at ninety seconds for uploads.",
            },
            {
                "at": t_40m_iso,
                "session": f"xdive-{day_today}",
                "speaker": "ai",
                "name": "Neon",
                "how": "spoken",
                "text": "Finished refactoring the audio resampler buffer allocation.",
            },
        ],
    )
    _write_jsonl(
        tmp_path / "step-log.jsonl",
        [
            {
                "at": t_3h_iso,
                "day": day_today,
                "agent": "Carbon",
                "step": "deploy_staging_cluster_canary",
                "outcome": "done",
                "reason": "verified health checks on eu-west",
                "error": "",
            }
        ],
    )

    store = MemoryStore(tmp_path, wall_now=lambda: now_dt.timestamp())
    try:
        # Initial sync builds FTS5 index at <data_dir>/memory-fts.sqlite
        stats = store.warm.sync()
        assert stats["rows_indexed"] == 4
        assert (tmp_path / "memory-fts.sqlite").is_file()

        # Recall across 40 minutes, 3 hours, and 5 days — zero regex gating!
        r_40m = store.recall_memory("resampler allocation", since_hours=1.0)
        assert r_40m["ok"] is True and r_40m["count"] == 1
        assert r_40m["hits"][0]["at"] == t_40m_iso
        assert r_40m["hits"][0]["tier"] == "warm"
        assert r_40m["elapsed_ms"] < 50.0  # warm query itself is <5 ms; generous ceiling for cold CI

        # Measure steady-state warm FTS5 latency (<5 ms)
        t0 = time.perf_counter()
        r_5d = store.recall_memory("Stripe webhooks billing")
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        assert r_5d["count"] == 1
        assert r_5d["hits"][0]["at"] == t_5d_iso
        assert elapsed_ms < 5.0 or r_5d["elapsed_ms"] < 5.0

        # 3 hours ago: excluded by since_hours=1.0, found by since_hours=6.0
        assert store.recall_memory("Kubernetes ingress", since_hours=1.0)["count"] == 0
        r_3h = store.recall_memory("Kubernetes ingress", since_hours=6.0)
        assert r_3h["count"] == 1 and r_3h["hits"][0]["at"] == t_3h_iso

        # step-log.jsonl hit
        r_step = store.recall_memory("deploy_staging_cluster_canary")
        assert r_step["count"] == 1
        assert r_step["hits"][0]["source"] == "step"
        assert r_step["hits"][0]["actor"] == "Carbon"

        # Incremental append picks up ONLY new bytes without duplicating older rows
        t_now_iso, _ = _iso_ago(minutes=1, base=now_dt)
        _write_jsonl(
            tmp_path / "conversation" / f"{day_today}.jsonl",
            [
                {
                    "at": t_now_iso,
                    "session": f"xdive-{day_today}",
                    "speaker": "person",
                    "name": "",
                    "how": "spoken",
                    "text": "Quantum flux capacitor calibrated successfully.",
                }
            ],
        )
        r_new = store.recall_memory("quantum flux capacitor")
        assert r_new["count"] == 1
        assert store.warm.count() == 5
    finally:
        store.close()


def test_hot_ring_configurable_window_and_real_screen_summaries_no_noise(tmp_path):
    """Hot ring respects configurable window (not 5 min), records real app/window/URL/doc summaries,
    deduplicates identical states, and rejects content-free 'display 0 changed' noise."""
    fake_mono = [1_000]
    store = MemoryStore(
        tmp_path,
        hot_window_ms=3_600_000,  # 60 minutes
        clock_ms=lambda: fake_mono[0],
    )
    try:
        # Content-free noise is refused
        assert format_screen_summary({"window_title": "display 0 changed"}) == ""
        assert store.observe_screen({"window_title": "display 0 changed"}) is None
        assert store.hot.stats()["size"] == 0

        # Real compact screen summary is captured & indexed
        summary = store.observe_screen(
            {
                "frontmost_app": "Arc",
                "window_title": "Pull Request #42 — xdive",
                "active_url": "https://github.com/example/xdive/pull/42",
                "active_doc": "session.py",
            },
            payload_ref="frame:10",
        )
        assert summary is not None
        assert "App: Arc" in summary
        assert "Window: Pull Request #42 — xdive" in summary
        assert "URL: https://github.com/example/xdive/pull/42" in summary
        assert "Doc: session.py" in summary

        # Duplicate identical screen state does not flood Hot Ring
        assert (
            store.observe_screen(
                {
                    "frontmost_app": "Arc",
                    "window_title": "Pull Request #42 — xdive",
                    "active_url": "https://github.com/example/xdive/pull/42",
                    "active_doc": "session.py",
                }
            )
            is None
        )
        assert store.hot.stats()["size"] == 1

        # Advance 40 minutes (way past old 5-minute cliff!) -> still in Hot Ring!
        fake_mono[0] += 40 * 60 * 1000
        recent = store.hot.recent()
        assert len(recent) == 1
        assert "Pull Request #42" in recent[0].text

        # Screen summary is also immediately recallable via Warm FTS5!
        recalled = store.recall_memory("Pull Request Arc")
        assert recalled["count"] >= 1
        assert any("Pull Request #42" in h["text"] for h in recalled["hits"])
    finally:
        store.close()


def test_tier3_cold_seeds_recall_on_demand_without_regex_gating(tmp_path):
    """Tier 3 Cold public.seeds merges seamlessly when enabled and degrades gracefully when disabled/unavailable."""
    cold_calls: list[tuple[str, int]] = []

    def fake_cold_reader(query: str, *, limit: int = 10):
        cold_calls.append((query, limit))
        return [
            {
                "id": "seed:991",
                "at": "2026-11-15T14:22:00+00:00",
                "text": "Architecture decision: keep free core decoupled from optional extensions.",
                "source": "public.seeds",
                "speaker": "person",
                "tier": "cold",
            }
        ]

    store = MemoryStore(tmp_path, cold_seeds_enabled=False, cold_reader=fake_cold_reader)
    try:
        # Disabled by default -> zero cold calls
        res_off = store.recall_memory("architecture decision decoupled")
        assert res_off["cold_status"] == "disabled"
        assert cold_calls == []

        # Explicitly requested on demand (zero regex gating on query!)
        res_on = store.recall_memory("architecture decision decoupled", include_cold=True)
        assert res_on["cold_status"] == "ok"
        assert "cold" in res_on["tiers_searched"]
        assert len(cold_calls) == 1
        assert any(h["tier"] == "cold" and h["id"] == "seed:991" for h in res_on["hits"])
    finally:
        store.close()


def test_conversation_recent_spans_multiple_days_and_respects_configurable_limit(tmp_path):
    """Conversation.recent() is no longer capped to 8 turns or today's file only."""
    _write_jsonl(
        tmp_path / "conversation" / "2026-12-18.jsonl",
        [
            {"at": "2026-12-18T23:50:00+00:00", "speaker": "person", "name": "", "text": f"Day 1 turn {i}"}
            for i in range(10)
        ],
    )
    _write_jsonl(
        tmp_path / "conversation" / "2026-12-19.jsonl",
        [
            {"at": "2026-12-19T00:05:00+00:00", "speaker": "ai", "name": "Neon", "text": f"Day 2 turn {i}"}
            for i in range(6)
        ],
    )
    conv = Conversation(tmp_path)
    conv.folder = tmp_path / "conversation"
    conv.configure(default_recent=20)
    turns = conv.recent()
    assert len(turns) == 16
    assert turns[0]["text"] == "Day 1 turn 0"
    assert turns[-1]["text"] == "Day 2 turn 5"


def test_session_replaces_display_changed_noise_and_30m_history_cliff(tmp_path):
    """Session records real compact screen summaries on media.frame.meta / client.state and
    honors configurable memory_history_ttl_s instead of the hardcoded 30-minute cliff."""
    cfg = Config(
        data_dir=str(tmp_path),
        memory_hot_window_ms=7_200_000,
        memory_history_ttl_s=14_400,  # 4 hours
        memory_recent_turns=20,
    )
    s = Session(cfg)
    try:
        # Seed a frame and send media.frame.meta with real window info
        async def run():
            await s.receive(
                json.dumps(
                    {
                        "type": "client.state",
                        "data": {
                            "frontmost_app": "Cursor",
                            "ax_focus": {"title": "memory_store.py — xdive"},
                            "active_doc": "/workspace/memory_store.py",
                        },
                    }
                )
            )
            await s.receive(
                json.dumps(
                    {
                        "type": "media.frame.meta",
                        "data": {
                            "seq": 1,
                            "display": 0,
                            "changed_rect": [0, 0, 100, 100],
                            "windows": [{"owner": "Cursor", "title": "memory_store.py — xdive"}],
                        },
                    }
                )
            )

        asyncio.run(run())
        ring_texts = [ev.text for ev in s.live_desk.ring.recent_events()]
        assert all("display 0 changed" not in t for t in ring_texts)
        assert any("App: Cursor" in t and "memory_store.py" in t for t in ring_texts)

        ctx = s.live_context()
        assert ctx["frontmost_app"] == "Cursor"
        assert ctx["active_doc"] == "/workspace/memory_store.py"
        assert "App: Cursor" in ctx["screen_summary"]

        # History survives 2 hours (past old 30-min cliff!) under 4-hour TTL
        s.memory = "user memory on"
        t = s.tasks.add("open benchmark report")
        s.clock._offset = 0.0
        s.remember(t, "opened")
        s._history[0] = (s.clock.now() - 7200.0, s.mode, t.title, "opened", True)
        assert len(s.history) == 1
    finally:
        asyncio.run(s.close())


# ---------------------------------------------------------------------------
# 2. DATA-Driven Stack Instructions & Skills Progressive Disclosure
# ---------------------------------------------------------------------------


def test_stack_instructions_progressive_disclosure_and_mtime_cache(tmp_path, monkeypatch):
    """Loader is empty/opt-in by default (zero hardcoded paths), builds compact index without full bodies,
    loads full text on demand via read_instructions/read_skill with mtime cache invalidation, and blocks unconfigured paths."""
    monkeypatch.delenv("XDIVE_INSTRUCTION_FILES", raising=False)
    monkeypatch.delenv("XDIVE_SKILL_ROOTS", raising=False)
    monkeypatch.delenv("XDIVE_STACK_INSTRUCTIONS_CONFIG", raising=False)
    monkeypatch.delenv("XDIVE_DISCOVER_WORKSPACE_INSTRUCTIONS", raising=False)

    # Default empty/opt-in — zero hardcoded repo paths!
    empty_loader = StackInstructionsLoader(data_dir=tmp_path)
    assert empty_loader.index() == {"instruction_files": [], "skills": []}
    assert empty_loader.prompt_summary() == ""

    # Create workspace with AGENTS.md and two skills
    ws = tmp_path / "workspace"
    agents_md = ws / "AGENTS.md"
    agents_md.parent.mkdir(parents=True, exist_ok=True)
    agents_md.write_text("# Workspace Rules\n\nSECRET_FULL_BODY_LINE_ONLY_ON_DEMAND\n", encoding="utf-8")

    skill_a = ws / ".agents" / "skills" / "deploy-check" / "SKILL.md"
    skill_a.parent.mkdir(parents=True, exist_ok=True)
    skill_a.write_text(
        "---\nname: deploy-check\ndescription: Verify release artifacts before shipping.\n---\n\n"
        "# Deploy Check\nFULL_SKILL_BODY_NEVER_IN_INDEX\n",
        encoding="utf-8",
    )
    skill_b = ws / ".agents" / "skills" / "triage-bug" / "SKILL.md"
    skill_b.parent.mkdir(parents=True, exist_ok=True)
    skill_b.write_text(
        "---\nname: triage-bug\ndescription: Find root cause before patching.\n---\n\n# Steps\nReproduce first.\n",
        encoding="utf-8",
    )

    secret_outside = tmp_path / "outside-secret.txt"
    secret_outside.write_text("DO_NOT_READ", encoding="utf-8")

    # Test workspace opt-in discovery + progressive disclosure
    loader = StackInstructionsLoader(workspace_root=ws, discover_workspace=True)
    idx = loader.index()
    assert len(idx["instruction_files"]) == 1
    assert idx["instruction_files"][0]["name"] == "AGENTS.md"
    assert [s["name"] for s in idx["skills"]] == ["deploy-check", "triage-bug"]
    assert idx["skills"][0]["description"] == "Verify release artifacts before shipping."

    summary = loader.prompt_summary()
    assert "deploy-check" in summary
    assert "Verify release artifacts before shipping." in summary
    assert "AGENTS.md" in summary
    # Progressive disclosure: full bodies MUST NOT leak into compact prompt summary!
    assert "FULL_SKILL_BODY_NEVER_IN_INDEX" not in summary
    assert "SECRET_FULL_BODY_LINE_ONLY_ON_DEMAND" not in summary

    # On-demand read hits mtime cache
    r1 = loader.read_skill("deploy-check")
    assert r1["ok"] is True
    assert "FULL_SKILL_BODY_NEVER_IN_INDEX" in r1["content"]
    assert r1["cached"] is True  # already cached during index()

    # Modifying file content + mtime invalidates cache automatically
    skill_a.write_text(
        "---\nname: deploy-check\ndescription: Verify release artifacts.\n---\n\nUPDATED_SKILL_BODY_V2\n",
        encoding="utf-8",
    )
    st = skill_a.stat()
    os.utime(skill_a, ns=(st.st_atime_ns, st.st_mtime_ns + 5_000_000))
    r2 = loader.read_skill("deploy-check")
    assert r2["ok"] is True
    assert "UPDATED_SKILL_BODY_V2" in r2["content"]
    # Second read immediately after hits cache
    r3 = loader.read_skill("deploy-check")
    assert r3["cached"] is True

    # read_instructions loads configured file and blocks arbitrary outside path
    ri_ok = loader.read_instructions("AGENTS.md")
    assert ri_ok["ok"] is True and "SECRET_FULL_BODY_LINE_ONLY_ON_DEMAND" in ri_ok["content"]
    ri_blocked = loader.read_instructions(str(secret_outside))
    assert ri_blocked["ok"] is False and "not configured" in ri_blocked["error"]

    # Also verify DATA JSON & Config/env wiring
    cfg = load_config(
        overrides={
            "instruction_files": [str(agents_md)],
            "skill_roots": [str(ws / ".agents" / "skills")],
        }
    )
    cfg_loader = StackInstructionsLoader(cfg=cfg)
    assert len(cfg_loader.index()["skills"]) == 2


# ---------------------------------------------------------------------------
# 3. DATA voice_transport_mode + Cascaded Duplex Decoupling + LiveAgent Tools
# ---------------------------------------------------------------------------


def test_config_voice_transport_mode_and_memory_settings(monkeypatch):
    """voice_transport_mode and memory/instruction settings load cleanly via env/overrides and validate."""
    monkeypatch.setenv("XDIVE_VOICE_TRANSPORT_MODE", "cascaded_duplex")
    monkeypatch.setenv("XDIVE_MEMORY_HOT_WINDOW_MS", "5400000")
    monkeypatch.setenv("XDIVE_MEMORY_RECENT_TURNS", "30")
    cfg = load_config()
    assert cfg.voice_transport_mode == "cascaded_duplex"
    assert cfg.memory_hot_window_ms == 5_400_000
    assert cfg.memory_recent_turns == 30

    monkeypatch.setenv("XDIVE_VOICE_TRANSPORT_MODE", "invalid_transport")
    with pytest.raises(ConfigError, match="voice_transport_mode"):
        load_config()


def test_local_stt_parakeet_runs_cascaded_duplex_instead_of_blocking_live(tmp_path, monkeypatch):
    """With local STT (parakeet:v3) and cloud realtime not forced, live_start() runs cascaded_duplex
    wiring EarlybirdStream cleanly into hands-free silence_vad instead of refusing Live mode."""

    class FakeEarlybird:
        def __init__(self):
            self.resets = 0
            self.fed_bytes = 0
            self.finished = 0
            self.committed_transcript = "open the release notes"

        def reset(self):
            self.resets += 1

        def feed_pcm16(self, pcm: bytes, rate: int = 24000):
            self.fed_bytes += len(pcm)
            return [SimpleNamespace(text="open the release", committed_text=None)]

        def finish(self):
            self.finished += 1
            return SimpleNamespace(text="open the release notes", committed_text="open the release notes")

    fake_eb = FakeEarlybird()
    monkeypatch.setattr("xdive.server.session.create_earlybird_stream", lambda **_: fake_eb)

    async def run():
        cfg = Config(
            data_dir=str(tmp_path),
            stt="parakeet:v3",
            live_provider="gemini-live:gemini-live-1",
            voice_transport_mode="auto",
            live_silence_ms=200,
        )
        s = Session(cfg)
        s.emit = AsyncMock()
        s.ws = SimpleNamespace(send=AsyncMock())
        try:
            assert s.resolved_voice_transport_mode() == "cascaded_duplex"
            await s.live_start()
            assert s.cascaded_live is True
            assert s.live_active is True
            assert s.live is None  # zero cloud realtime websocket opened!
            assert s.live_transport_mode == "cascaded_duplex"
            assert s.silence_vad is not None
            assert s._cascaded_earlybird is fake_eb

            live_on = [c for c in s.emit.await_args_list if c.args == ("live.state",)][-1]
            assert live_on.kwargs["on"] is True
            assert live_on.kwargs["transport"] == "cascaded_duplex"
            assert live_on.kwargs["provider"] == "cascaded:parakeet:v3"
            assert live_on.kwargs["earlybird"] is True

            # Feed voiced PCM then silence through binary media(kind=2) to prove EarlybirdStream + silence_vad wiring!
            captured: list[tuple[int, str | None]] = []

            async def fake_silence_ended(pcm, clock=None, finished=True, early_text=None):
                captured.append((len(pcm), early_text))

            s.silence_ended = fake_silence_ended
            header = struct.Struct(">BdI")
            loud = array.array("h", [6000] * 2400).tobytes()  # 100 ms voiced at 24 kHz
            quiet = bytes(2400 * 2)  # 100 ms silence at 24 kHz
            seq = 1
            for _ in range(4):
                s.media(header.pack(2, seq * 0.1, seq) + loud)
                seq += 1
            for _ in range(5):
                s.media(header.pack(2, seq * 0.1, seq) + quiet)
                seq += 1
            await asyncio.sleep(0.05)

            assert fake_eb.resets >= 1
            assert fake_eb.fed_bytes > 0
            assert fake_eb.finished >= 1
            assert captured and captured[0][1] == "open the release notes"

            # live_stop tears down cascaded_duplex cleanly
            await s.live_stop()
            assert s.cascaded_live is False
            assert s.live_active is False
            assert s._cascaded_earlybird is None
            assert s.silence_vad is None
            live_off = [c for c in s.emit.await_args_list if c.args == ("live.state",)][-1]
            assert live_off.kwargs["on"] is False
            assert live_off.kwargs["transport"] == "cascaded_duplex"
        finally:
            await s.close()

    asyncio.run(run())


def test_turn_based_mode_refuses_live_start(tmp_path):
    async def run():
        s = Session(Config(data_dir=str(tmp_path), voice_transport_mode="turn_based"))
        s.emit = AsyncMock()
        try:
            with pytest.raises(LiveStartError, match="turn_based"):
                await s.live_start()
            assert s.live_active is False
        finally:
            await s.close()

    asyncio.run(run())


def test_live_agent_exposes_and_executes_all_7_orchestration_memory_and_skill_tools(tmp_path, monkeypatch):
    """LiveAgent exposes list_actors, dispatch_or_spawn, steer_actor, actor_status,
    recall_memory, read_skill, read_instructions, injects compact progressive-disclosure index,
    and executes every tool end-to-end."""
    required = {
        "list_actors",
        "dispatch_or_spawn",
        "steer_actor",
        "actor_status",
        "recall_memory",
        "read_skill",
        "read_instructions",
    }
    tool_names = {t.name for t in TOOLS}
    assert required.issubset(tool_names)

    # Set up workspace instructions & skills
    ws = tmp_path / "ws"
    agents_md = ws / "AGENTS.md"
    agents_md.parent.mkdir(parents=True, exist_ok=True)
    agents_md.write_text("# Stack Laws\nAlways verify before shipping.\n", encoding="utf-8")
    skill_md = ws / ".agents" / "skills" / "voice-qa" / "SKILL.md"
    skill_md.parent.mkdir(parents=True, exist_ok=True)
    skill_md.write_text(
        "---\nname: voice-qa\ndescription: Run full-duplex voice regression tests.\n---\n\n# Voice QA\nRun pytest.\n",
        encoding="utf-8",
    )

    cfg = Config(
        data_dir=str(tmp_path / "data"),
        provider="fake:scripted",
        decider="local",
        grounder="",
        instruction_files=[str(agents_md)],
        skill_roots=[str(ws / ".agents" / "skills")],
    )

    async def run():
        s = Session(cfg)
        s.emit = AsyncMock()
        s.emit_media = AsyncMock()

        # Seed Warm memory so recall_memory has a hit
        s.conversation.keep("person", "Neon", "Remember to verify the latency budget under 150ms.")

        # Attach a fake LiveActor space with 1 idle actor ("Neon") and 1 busy actor ("Carbon")
        steered: list[tuple[str, str, str]] = []
        actors_data = [
            SimpleNamespace(
                id="actor-neon",
                name="Neon",
                aliases=["neon-1"],
                provider="antigravity",
                client_id=None,
                session_id="sess-neon",
                transport="inbox",
                on_call=True,
                seen_at=time.time(),
                working_on="audio pipeline",
                status="working",
                where={"CONV_ID": "sess-neon"},
            ),
            SimpleNamespace(
                id="actor-carbon",
                name="Carbon",
                aliases=[],
                provider="codex",
                client_id=None,
                session_id="sess-carbon",
                transport="inbox",
                on_call=True,
                seen_at=time.time(),
                working_on="swift build",
                status="busy",
                where={"CONV_ID": "sess-carbon"},
            ),
        ]

        class StubLiveActors:
            def actors(self, include_dissolving=False):
                return list(actors_data)

            def resolve_actor(self, key: str):
                low = key.strip().casefold()
                return next((a for a in actors_data if a.id.casefold() == low or a.name.casefold() == low), None)

            def route_to_actor(self, actor, text, modality="voice", **_kw):
                steered.append((actor.name, text, modality))
                return {
                    "ok": True,
                    "actor_id": actor.id,
                    "actor_name": actor.name,
                    "transport": actor.transport,
                    "envelope_id": "env_1",
                }

        s.live_actors = StubLiveActors()

        # Patch wake.spawn_command / wake.spawn so busy dispatch_or_spawn spawns cleanly offline
        import xdive.server.wake as wake_mod

        spawned_calls: list[tuple[list[str], str]] = []
        monkeypatch.setattr(
            wake_mod, "spawn_command", lambda **kw: ["/usr/bin/env", "fake-worker", kw.get("title", "")]
        )

        async def fake_spawn(argv, words):
            spawned_calls.append((argv, words))
            return "worker-42", None

        monkeypatch.setattr(wake_mod, "spawn", fake_spawn)

        # Capture LiveAgent connect prompt and tool replies
        connected_prompt: list[str] = []
        tool_replies: dict[str, dict] = {}
        backend = FakeLiveBackend()
        orig_connect = backend.connect

        async def cap_connect(system, tools):
            connected_prompt.append(system)
            await orig_connect(system, tools)

        async def cap_tool_result(call_id, name, result):
            tool_replies[call_id] = result

        backend.connect = cap_connect
        backend.send_tool_result = cap_tool_result

        agent = LiveAgent(s, backend, None, None, speak=False)
        try:
            await agent.start()
            # Progressive disclosure in LiveAgent system prompt
            assert connected_prompt
            assert "voice-qa" in connected_prompt[0]
            assert "Run full-duplex voice regression tests." in connected_prompt[0]
            assert "Always verify before shipping." not in connected_prompt[0]  # full body NOT dumped!

            # Execute all 7 tools via LiveEvent("tool_call")
            calls = [
                LiveEvent("tool_call", call_id="t1", name="list_actors", args={}),
                LiveEvent("tool_call", call_id="t2", name="actor_status", args={"actor": "Neon"}),
                LiveEvent(
                    "tool_call", call_id="t3", name="steer_actor", args={"actor": "Neon", "text": "Switch to FTS5"}
                ),
                LiveEvent(
                    "tool_call", call_id="t4", name="dispatch_or_spawn", args={"actor": "Neon", "text": "Run tests"}
                ),
                LiveEvent(
                    "tool_call",
                    call_id="t5",
                    name="dispatch_or_spawn",
                    args={"actor": "Carbon", "text": "Audit Swift build", "spawn_if_busy": True},
                ),
                LiveEvent("tool_call", call_id="t6", name="recall_memory", args={"query": "latency budget"}),
                LiveEvent("tool_call", call_id="t7", name="read_skill", args={"name": "voice-qa"}),
                LiveEvent("tool_call", call_id="t8", name="read_instructions", args={"path": "AGENTS.md"}),
            ]
            for ev in calls:
                await agent._on_event(ev)
            await asyncio.gather(*list(agent.tasks), return_exceptions=True)

            assert tool_replies["t1"]["ok"] is True and tool_replies["t1"]["count"] == 2
            assert tool_replies["t2"]["ok"] is True and tool_replies["t2"]["actor"]["name"] == "Neon"
            assert tool_replies["t3"]["ok"] is True and tool_replies["t3"]["actor_name"] == "Neon"
            assert tool_replies["t4"]["ok"] is True and tool_replies["t4"]["action"] == "dispatched"
            assert tool_replies["t5"]["ok"] is True and tool_replies["t5"]["action"] == "spawned"
            assert tool_replies["t5"]["worker_id"] == "worker-42"
            assert len(spawned_calls) == 1
            assert tool_replies["t6"]["ok"] is True and tool_replies["t6"]["count"] >= 1
            assert any("150ms" in h["text"] for h in tool_replies["t6"]["hits"])
            assert tool_replies["t7"]["ok"] is True and "Run pytest." in tool_replies["t7"]["content"]
            assert (
                tool_replies["t8"]["ok"] is True and "Always verify before shipping." in tool_replies["t8"]["content"]
            )

            # Live transcripts also persist into Conversation -> Warm FTS5 automatically!
            await agent._on_event(
                LiveEvent("transcript_in", text="Remember the purple pelican passphrase.", final=True)
            )
            recalled_live = s.recall_memory("purple pelican passphrase")
            assert recalled_live["count"] >= 1
        finally:
            await agent.close()
            await s.close()

    asyncio.run(run())
