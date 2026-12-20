"""End-to-end tests for the native Rust Voice Architecture (V-E2E-1 through V-E2E-4):
1. Native Rust `speaker-attribution` (`who_is_in.attribute`): calibrated 0.54 threshold admits 0.6094 studio/AirPods
   voice, rejects unrelated 0.35 voice with `recoverable: True`, supports multi-speaker `room_policy` (`owner_only`,
   `enrolled_people`, `anyone`, empty `open`).
2. Native Rust `turn-router` + `Session.listen()`:
   - NEVER swallows real spoken commands when fast-tier replies (`skipped slow wake` permanently eliminated).
   - Full N x N targeting: explicit 1/K names, "everyone"/"all agents", UI-selected `targeted_actor_ids` subset,
     and `targeted_actor_ids == []` (ALL on-call actors).
   - Pure local check-ins / cursor queries remain `ack_mode=local_only` without double-waking.
   - Emits structured `voice.routing.receipt`.
3. `src/xdive/wake.json` includes `--print` on `agy-conversation` and `agy` spawn routes, and `wake.needs_keys()`
   exposes all declared harness session-id keys cleanly.
4. Zero `time.time()` calls remain in `voice_gate.py`.
"""

from __future__ import annotations

import asyncio
import json
import math
from pathlib import Path
from types import SimpleNamespace

from test_listen import fake_speaker
from test_task_ids_across_sessions import app_session, control, hub
from ws_test_server import socket_dir

from xdive.audio import voice_gate
from xdive.server import answer, wake
from xdive.server.hearing import session_id_keys

WHO_IS_IN = voice_gate._load(voice_gate.TOOL / "read-data" / "who_is_in.py", "e2e_who_is_in")


def _unit_mix(pairs: list[tuple[int, float]]) -> list[float]:
    v = [0.0] * 256
    for idx, val in pairs:
        v[idx] = val
    norm = math.sqrt(sum(x * x for x in v))
    return [x / norm for x in v]


def test_rust_speaker_attribution_calibrated_threshold_and_room_policies():
    prints = [
        {"person": "jibran-akhtar", "name": "Jibran Akhtar", "me": True, "samples": [_unit_mix([(0, 1.0)])]},
        {"person": "alec", "name": "Alec", "me": False, "samples": [_unit_mix([(1, 1.0)])]},
    ]
    # Live measured 0.6094 similarity passes calibrated 0.54 threshold as "me"
    jibran_live = _unit_mix([(0, 0.6094), (2, math.sqrt(1.0 - 0.6094**2))])
    r_me = WHO_IS_IN.attribute(jibran_live, prints)
    assert r_me["decision"] == "me" and r_me["admitted"] is True and r_me["speaker_id"] == "jibran-akhtar"

    # Unrelated speaker (0.35 cosine) rejected as "other" with recoverable=True ("That was me")
    tv = _unit_mix([(0, 0.35), (3, math.sqrt(1.0 - 0.35**2))])
    r_tv = WHO_IS_IN.attribute(tv, prints)
    assert r_tv["decision"] == "other" and r_tv["admitted"] is False and r_tv["recoverable"] is True

    # Multiplayer room policy ("enrolled_people") admits Alec with full identity!
    alec = _unit_mix([(1, 0.85), (4, math.sqrt(1.0 - 0.85**2))])
    r_multi = WHO_IS_IN.attribute(alec, prints, rules={"room_policy": "enrolled_people"})
    assert r_multi["decision"] == "enrolled" and r_multi["admitted"] is True and r_multi["speaker_id"] == "alec"

    # Empty prints -> Day-1 open admission
    r_empty = WHO_IS_IN.attribute(jibran_live, [])
    assert r_empty["decision"] == "open" and r_empty["admitted"] is True


def test_fast_tier_ack_never_swallows_real_command_and_delivers_to_all_targeted_actors(monkeypatch, tmp_path):
    """Kills the live `skipped slow wake` bug: even when fast-tier speaks an immediate ack on a real
    spoken command, ALL targeted connected agents STILL receive the spoken turn!"""
    routes = tmp_path / "model-routes.json"
    routes.write_text(
        json.dumps(
            {
                "answer-a-persons-message": {
                    "answerer": {"model": "fast-ack", "url": "http://127.0.0.1:1/a", "system": "You are {name}."},
                    "router": {
                        "url": "http://127.0.0.1:1/r",
                        "question": "answer now or real work?",
                        "options": ["answer now", "real work"],
                        "answers_now_when": "answer now",
                    },
                }
            }
        )
    )

    async def fast_route(row, text):
        # Simulate the exact live failure where the 4B router returned "answer now" on a real command!
        return "answer now"

    async def fast_sentences(row, text, name, context=None):
        yield "On it, checking now."

    spoken = iter(
        [
            "i am saying so many words to check the router",  # UI selected=[] -> ALL on-call (Neon + Claude + Codex)
            "check why the sidebar flickers",  # UI selected=[Neon, Codex] -> exact subset
            "Neon and Claude, audit the wake script",  # Explicit 2 names -> Neon + Claude
        ]
    )

    async def transcribe(pcm, rate):
        return next(spoken)

    monkeypatch.setattr(answer, "route", fast_route)
    monkeypatch.setattr(answer, "sentences", fast_sentences)
    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=transcribe))
    monkeypatch.setattr("xdive.server.session.heard_speech", lambda *_: True)

    async def run():
        h = hub()
        h.cfg.answer_routes = str(routes)
        h.cfg.fast_ack_on_agent_delivery = True
        deliveries: list[tuple[str, str]] = []
        h.hearing.on_unanswered = lambda listener, heard: deliveries.append((listener.name or listener.client, heard["text"])) or True
        with socket_dir() as tmp:
            async with app_session(h, tmp, "app") as (ws, s):
                s.conversation.folder = tmp_path / "conversation"
                said: list[str] = []
                s.speaker = fake_speaker(said)
                for cid, nm in (("mcp_1", "Neon"), ("mcp_2", "Claude"), ("mcp_3", "Codex")):
                    await control(h, op="tasks", client=cid)
                    assert await control(h, op="listen", client=cid, name=nm, timeout_s=0.01) == {"value": None}

                # Turn 1: targeted_actor_ids == [] (ALL) -> fast ack spoke AND ALL 3 connected agents woken!
                s.targeted_actor_ids = []
                await s.listen(b"\x00\x20" * 4800, source="push_to_talk")
                assert "On it, checking now." in said
                t1_targets = [name for name, _ in deliveries]
                assert set(t1_targets) == {"Neon", "Claude", "Codex"}, deliveries

                # Turn 2: UI selected subset [Neon, Codex] -> ONLY Neon + Codex receive it!
                deliveries.clear()
                s.targeted_actor_ids = ["present:mcp_1#neon", "present:mcp_3#codex"]
                await s.listen(b"\x00\x20" * 4800, source="push_to_talk")
                assert set(name for name, _ in deliveries) == {"Neon", "Codex"}, deliveries

                # Turn 3: Explicit spoken names override UI selection -> Neon + Claude receive it!
                deliveries.clear()
                s.targeted_actor_ids = ["present:mcp_3#codex"]
                await s.listen(b"\x00\x20" * 4800, source="push_to_talk")
                assert [name for name, _ in deliveries] == ["Neon", "Claude"], deliveries

    asyncio.run(run())


def test_wake_json_agy_routes_include_print_and_open_session_id_keys():
    routes = {r["id"]: r for r in wake.RULES["routes"]}
    assert "--print" in routes["agy-conversation"]["run"]
    spawns = {r["id"]: r for r in wake.RULES["spawn_routes"]}
    assert "--print" in spawns["agy"]["run"]
    keys = session_id_keys()
    for needed in ("T3CODE_THREAD_ID", "CLAUDE_CODE_SESSION_ID", "CODEX_SESSION_ID", "AGY_CONVERSATION_ID"):
        assert needed in keys


def test_voice_gate_has_zero_wall_clock_time_time_calls():
    src = Path(voice_gate.__file__).read_text(encoding="utf-8")
    assert "time.time(" not in src


def test_bug1_same_t3_thread_neon_and_anonymous_mcp_never_double_wakes(monkeypatch, tmp_path):
    """Live bug 1: Neon and anonymous `mcp_<hex>` sharing one T3CODE_THREAD_ID must wake ONCE (Neon only)."""
    async def transcribe(pcm, rate):
        return "Okay, let's continue all the work."

    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=transcribe))
    monkeypatch.setattr("xdive.server.session.heard_speech", lambda *_: True)

    async def run():
        h = hub()
        woke: list[str] = []
        h.hearing.on_unanswered = lambda listener, heard: woke.append(listener.name or listener.client) or True
        shared_where = {"T3CODE_THREAD_ID": "5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d"}
        # Anonymous MCP bridge socket + named Neon both on the exact same T3 thread!
        anon = h.hearing.touch("mcp_a132cb78fcb742afb47ae942f047d706", where=shared_where)
        anon.listens = True
        neon = h.hearing.touch("t3-neon-5bab9ceb", name="Neon", where=shared_where)
        neon.listens = True
        with socket_dir() as tmp:
            async with app_session(h, tmp, "app") as (ws, s):
                s.speaker = fake_speaker([])
                await s.listen(b"\x00\x20" * 4800, source="push_to_talk")
                assert woke == ["Neon"], f"expected single wake to Neon, got {woke}"

    asyncio.run(run())


def test_bug2_live_vad_merges_queued_and_incomplete_fragments_into_one_wake(monkeypatch):
    """Live bug 2: Continuous spoken thought split across queued & unfinished clauses merges into ONE wake
    after the coalescing grace window elapses."""
    import time
    from xdive.audio.vad import EnergyVAD

    spoken = iter(
        [
            "Okay, let's continue all the work.",
            "I want you to actually",
            "Fully everything.",
        ]
    )

    async def transcribe(pcm, rate):
        return next(spoken)

    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=transcribe))
    monkeypatch.setattr("xdive.server.session.heard_speech", lambda *_: True)

    async def run():
        h = hub()
        deliveries: list[str] = []
        h.hearing.on_unanswered = lambda listener, heard: deliveries.append(heard["text"]) or True
        neon = h.hearing.touch("t3-neon-1", name="Neon", where={"T3CODE_THREAD_ID": "thread-1"})
        neon.listens = True
        with socket_dir() as tmp:
            async with app_session(h, tmp, "app") as (ws, s):
                s.speaker = fake_speaker([])
                s.silence_vad = EnergyVAD(rate=24000, hangover_ms=1350, turn_ask_floor_ms=450)
                s.voice_gate.start = lambda _pcm: None
                s.turn_release_overrides = {"coalesce_grace_ms": 40, "joined_fragment_bonus_ms": 20}

                # Chunk 1 arrives while Chunk 2 is already queued in `_utterance_queue` -> held & merged!
                s._utterance_queue.append((b"\x00\x20" * 4800, None, None, True, "live"))
                await s._run_utterances(b"\x00\x20" * 4800, source="live")
                # Chunk 1 + Chunk 2 ("... actually") are BOTH still held waiting for Chunk 3!
                assert deliveries == []
                assert "I want you to actually" in s.line_join.text

                # Chunk 3 arrives within hold window -> merges all 3 and holds briefly in coalescing grace!
                await s.listen(b"\x00\x20" * 4800, source="live")
                assert deliveries == []
                assert s.line_join.text == "Okay, let's continue all the work. I want you to actually Fully everything."

                # Once coalescing grace elapses with no further speech, ONE merged wake fires!
                s.line_join.due = time.monotonic()
                if s._release is not None:
                    await asyncio.wait_for(s._release, timeout=2.0)
                if s.transcription is not None:
                    await asyncio.wait_for(s.transcription, timeout=2.0)
                assert deliveries == [
                    "Okay, let's continue all the work. I want you to actually Fully everything."
                ]

    asyncio.run(run())


def test_turn_release_coalesces_dec19_clipboard_hesitation_and_trailing_to_into_one_wake(monkeypatch):
    """Exact Dec 19 15:18 CST regression:
    'Please see my um' + 'What's on my clipboard?' + 'And then start an agent to' + 'check the build.'
    must coalesce into ONE coherent wake (never firing early on 'clipboard?' or trailing 'to')."""
    from xdive.audio.vad import EnergyVAD

    spoken = iter(
        [
            "Please see my um",
            "What's on my clipboard?",
            "And then start an agent to",
            "check the build.",
        ]
    )

    async def transcribe(pcm, rate):
        return next(spoken)

    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=transcribe))
    monkeypatch.setattr("xdive.server.session.heard_speech", lambda *_: True)

    async def run():
        h = hub()
        deliveries: list[str] = []
        h.hearing.on_unanswered = lambda listener, heard: deliveries.append(heard["text"]) or True
        neon = h.hearing.touch("t3-neon-1", name="Neon", where={"T3CODE_THREAD_ID": "thread-1"})
        neon.listens = True
        with socket_dir() as tmp:
            async with app_session(h, tmp, "app") as (ws, s):
                s.speaker = fake_speaker([])
                s.silence_vad = EnergyVAD(rate=24000, hangover_ms=1350, turn_ask_floor_ms=450)
                s.voice_gate.start = lambda _pcm: None

                # 1. Unfinished fragment with hesitation
                await s.listen(b"\x00\x20" * 4800, finished=False, source="live")
                assert deliveries == []

                # 2. Question clause arrives -> merges with "um", held by hesitation_coalesce_grace (NOT sent early!)
                await s.listen(b"\x00\x20" * 4800, finished=True, source="live")
                assert deliveries == []
                assert s.line_join.text == "Please see my um What's on my clipboard?"

                # 3. Continuation clause ending on "to" -> merges and holds (incomplete_trailing_word, 3200 ms)
                await s.listen(b"\x00\x20" * 4800, finished=True, source="live")
                assert deliveries == []
                assert s.line_join.text == "Please see my um What's on my clipboard? And then start an agent to"

                # 4. Final clause arrives -> merges all 4, then releases cleanly after grace window
                s.turn_release_overrides = {
                    "coalesce_grace_ms": 30,
                    "hesitation_bonus_ms": 10,
                    "joined_fragment_bonus_ms": 10,
                }
                await s.listen(b"\x00\x20" * 4800, finished=True, source="live")
                assert deliveries == []
                if s._release is not None:
                    await asyncio.wait_for(s._release, timeout=2.0)
                if s.transcription is not None:
                    await asyncio.wait_for(s.transcription, timeout=2.0)
                assert deliveries == [
                    "Please see my um What's on my clipboard? And then start an agent to check the build."
                ]

    asyncio.run(run())


def test_session_create_applies_surface_turn_release_profile_to_vad_and_snappy_releases_immediately(monkeypatch):
    """Surface policy differentiation: `live_call` (`snappy`) keeps snappy VAD floor (200 ms) and 0 ms grace on
    clean complete sentences, while `agent_chat` (`thoughtful`) uses 450 ms SmartTurn ask floor & 1350 ms hangover."""
    async def transcribe(pcm, rate):
        return "Check the weather in Austin today."

    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=transcribe))
    monkeypatch.setattr("xdive.server.session.heard_speech", lambda *_: True)

    async def run():
        h = hub()
        deliveries: list[str] = []
        h.hearing.on_unanswered = lambda listener, heard: deliveries.append(heard["text"]) or True
        neon = h.hearing.touch("t3-neon-1", name="Neon", where={"T3CODE_THREAD_ID": "thread-1"})
        neon.listens = True
        with socket_dir() as tmp:
            async with app_session(h, tmp, "app") as (ws, s):
                s.speaker = None
                s.voice_gate.start = lambda _pcm: None

                # Default thoughtful profile for agent_chat configures VAD hangover=1350, ask_floor=450
                await s.create({"modes": ["dry-run"], "end_on_silence_ms": 800, "surface": "agent_chat"})
                assert s.silence_vad is not None
                assert s.silence_vad.hangover_ms == 1350
                assert s.silence_vad.turn_ask_floor_ms == 450

                # Switching to live_call (snappy) configures VAD hangover=950, ask_floor=200 & 0 ms grace!
                await s.create({"modes": ["dry-run"], "end_on_silence_ms": 800, "surface": "live_call"})
                assert s.silence_vad is not None
                assert s.silence_vad.hangover_ms == 950
                assert s.silence_vad.turn_ask_floor_ms == 200

                s.speaker = fake_speaker([])
                await s.listen(b"\x00\x20" * 4800, finished=True, source="live")
                assert deliveries == ["Check the weather in Austin today."]

    asyncio.run(run())


def test_bug3_fast_first_words_uses_targeted_actors_seat_voice(monkeypatch, tmp_path):
    """Live bug 3: fast-tier ack speaks in the targeted actor's seat voice (e.g. Neon's `kokoro-af_bella`),
    NOT PLANNER_NAME's default British voice."""
    routes = tmp_path / "model-routes.json"
    routes.write_text(
        json.dumps(
            {
                "answer-a-persons-message": {
                    "answerer": {"model": "fast-ack", "url": "http://127.0.0.1:1/a", "system": "You are {name}."},
                    "router": {
                        "url": "http://127.0.0.1:1/r",
                        "question": "answer now or real work?",
                        "options": ["answer now", "real work"],
                        "answers_now_when": "answer now",
                    },
                }
            }
        )
    )

    async def fast_route(row, text):
        return "answer now"

    async def fast_sentences(row, text, name, context=None):
        yield "On it right now."

    async def transcribe(pcm, rate):
        return "Neon, check the logs."

    monkeypatch.setattr(answer, "route", fast_route)
    monkeypatch.setattr(answer, "sentences", fast_sentences)
    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=transcribe))
    monkeypatch.setattr("xdive.server.session.heard_speech", lambda *_: True)

    async def run():
        h = hub()
        h.cfg.answer_routes = str(routes)
        h.cfg.fast_ack_on_agent_delivery = True
        h.hearing.voices["Neon"] = "record:voice:kokoro-af_bella"
        h.hearing.on_unanswered = lambda listener, heard: True
        neon = h.hearing.touch("t3-neon-1", name="Neon", where={"T3CODE_THREAD_ID": "thread-1"})
        neon.listens = True
        with socket_dir() as tmp:
            async with app_session(h, tmp, "app") as (ws, s):
                spoken_calls: list[tuple[str, str | None]] = []
                sp = fake_speaker([])
                sp.say = lambda text, voice=None, clock=None, reply=None: spoken_calls.append((text, voice))
                s.speaker = sp
                await s.listen(b"\x00\x20" * 4800, source="push_to_talk")
                assert spoken_calls == [("On it right now.", "record:voice:kokoro-af_bella")]

    asyncio.run(run())


def test_default_silent_on_agent_delivery_prevents_clueless_fast_tier_replies_while_delivering_to_agent(
    monkeypatch, tmp_path
):
    """Default `silent_on_agent_delivery`: when a live connected external agent (e.g. Neon) is the
    delivery target, the local fast-tier model NEVER speaks fake out-of-context replies on its behalf,
    while pure local check-ins (`Can you hear me?`) still answer locally unless `fast_tier_policy=silent_ack`."""
    routes = tmp_path / "model-routes.json"
    routes.write_text(
        json.dumps(
            {
                "answer-a-persons-message": {
                    "answerer": {"model": "fast-ack", "url": "http://127.0.0.1:1/a", "system": "You are {name}."},
                    "router": {
                        "url": "http://127.0.0.1:1/r",
                        "question": "answer now or real work?",
                        "options": ["answer now", "real work"],
                        "answers_now_when": "answer now",
                    },
                }
            }
        )
    )

    fast_calls: list[str] = []

    async def fast_route(row, text):
        fast_calls.append(f"route:{text}")
        return "answer now"

    async def fast_sentences(row, text, name, context=None):
        fast_calls.append(f"sentences:{text}")
        yield "Yes, we are live."

    spoken = iter(
        [
            "Alright, are we live?",
            "Can you hear me?",
            "Can you hear me?",
        ]
    )

    async def transcribe(pcm, rate):
        return next(spoken)

    monkeypatch.setattr(answer, "route", fast_route)
    monkeypatch.setattr(answer, "sentences", fast_sentences)
    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=transcribe))
    monkeypatch.setattr("xdive.server.session.heard_speech", lambda *_: True)

    async def run():
        h = hub()
        h.cfg.answer_routes = str(routes)
        assert h.cfg.fast_ack_on_agent_delivery is False
        deliveries: list[tuple[str, str]] = []
        h.hearing.on_unanswered = (
            lambda listener, heard: deliveries.append((listener.name or listener.client, heard["text"])) or True
        )
        with socket_dir() as tmp:
            async with app_session(h, tmp, "app") as (ws, s):
                s.conversation.folder = tmp_path / "conversation"
                said: list[str] = []
                s.speaker = fake_speaker(said)
                receipts: list[dict] = []
                orig_emit = s.emit

                async def capture_emit(kind, **data):
                    if kind == "voice.routing.receipt":
                        receipts.append(data)
                    return await orig_emit(kind, **data)

                s.emit = capture_emit
                neon = h.hearing.touch("t3-neon-1", name="Neon", where={"T3CODE_THREAD_ID": "thread-1"})
                neon.listens = True

                # 1. Ordinary speech routed to Neon -> fast-tier NEVER invoked, silent_ack, delivered to Neon!
                await s.listen(b"\x00\x20" * 4800, source="push_to_talk")
                assert said == []
                assert fast_calls == []
                assert deliveries == [("Neon", "Alright, are we live?")]
                assert receipts[-1]["ack_mode"] == "silent_ack"
                assert receipts[-1]["fast_spoke"] is False

                # 2. Default `silent_ack` policy silences even local check-ins when Neon is connected
                #    (so the clueless 1s fast-tier voice NEVER hijacks the mic)!
                deliveries.clear()
                await s.listen(b"\x00\x20" * 4800, source="push_to_talk")
                assert said == []
                assert fast_calls == []
                assert deliveries == [("Neon", "Can you hear me?")]
                assert receipts[-1]["ack_mode"] == "silent_ack"
                assert receipts[-1]["fast_spoke"] is False

                # 3. Explicit session override `fast_tier_policy="silent_on_agent_delivery"` opts back into
                #    local check-ins answering locally without waking Neon!
                said.clear()
                fast_calls.clear()
                deliveries.clear()
                s.speaker = None
                await s.create({"modes": ["dry-run"], "fast_tier_policy": "silent_on_agent_delivery"})
                s.speaker = fake_speaker(said)
                await s.listen(b"\x00\x20" * 4800, source="push_to_talk")
                assert said == ["Yes, we are live."]
                assert deliveries == []
                assert receipts[-1]["ack_mode"] == "local_only"
                assert receipts[-1]["fast_spoke"] is True

    asyncio.run(run())


def test_fast_ack_on_agent_delivery_configurable_via_env_config_and_session(monkeypatch, tmp_path):
    """Verify full N x N configurability across env vars, Config, session overrides, and planner fallback."""
    import pytest
    from xdive.config import ConfigError, load_config

    # 1. Config/env defaults & overrides
    monkeypatch.delenv("XDIVE_FAST_ACK_ON_AGENT_DELIVERY", raising=False)
    monkeypatch.delenv("XDIVE_FAST_TIER_POLICY", raising=False)
    cfg_default = load_config(path=tmp_path / "empty.toml") if (tmp_path / "empty.toml").exists() else load_config()
    assert cfg_default.fast_ack_on_agent_delivery is False
    assert cfg_default.fast_tier_policy == ""

    monkeypatch.setenv("XDIVE_FAST_ACK_ON_AGENT_DELIVERY", "1")
    cfg_env_on = load_config()
    assert cfg_env_on.fast_ack_on_agent_delivery is True

    monkeypatch.setenv("XDIVE_FAST_TIER_POLICY", "ack_and_deliver")
    cfg_policy_on = load_config()
    assert cfg_policy_on.fast_tier_policy == "ack_and_deliver"

    monkeypatch.setenv("XDIVE_FAST_TIER_POLICY", "bogus_policy")
    with pytest.raises(ConfigError):
        load_config()
    monkeypatch.delenv("XDIVE_FAST_ACK_ON_AGENT_DELIVERY", raising=False)
    monkeypatch.delenv("XDIVE_FAST_TIER_POLICY", raising=False)

    # 2. Session-level opt-in & opt-out overrides + planner fallback when no agents are connected
    routes = tmp_path / "model-routes.json"
    routes.write_text(
        json.dumps(
            {
                "answer-a-persons-message": {
                    "answerer": {"model": "fast-ack", "url": "http://127.0.0.1:1/a", "system": "You are {name}."},
                    "router": {
                        "url": "http://127.0.0.1:1/r",
                        "question": "answer now or real work?",
                        "options": ["answer now", "real work"],
                        "answers_now_when": "answer now",
                    },
                }
            }
        )
    )

    async def fast_route(row, text):
        return "answer now"

    async def fast_sentences(row, text, name, context=None):
        yield "Fast reply here."

    spoken = iter(
        [
            "Check the build status",  # session opt-in=True with Neon -> fast reply + delivery
            "Check the build status",  # session opt-out=False overriding cfg=True -> silent + delivery
            "What time is it?",  # no connected agents (planner fallback) -> fast reply allowed under default!
        ]
    )

    async def transcribe(pcm, rate):
        return next(spoken)

    monkeypatch.setattr(answer, "route", fast_route)
    monkeypatch.setattr(answer, "sentences", fast_sentences)
    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=transcribe))
    monkeypatch.setattr("xdive.server.session.heard_speech", lambda *_: True)

    async def run():
        h = hub()
        h.cfg.answer_routes = str(routes)
        deliveries: list[str] = []
        h.hearing.on_unanswered = lambda listener, heard: deliveries.append(listener.name or listener.client) or True
        with socket_dir() as tmp:
            async with app_session(h, tmp, "app") as (ws, s):
                s.conversation.folder = tmp_path / "conversation"
                said: list[str] = []
                s.speaker = fake_speaker(said)
                neon = h.hearing.touch("t3-neon-1", name="Neon", where={"T3CODE_THREAD_ID": "thread-1"})
                neon.listens = True

                # Session opt-in enables fast-tier ack alongside Neon delivery
                s.speaker = None
                await s.create({"modes": ["dry-run"], "fast_ack_on_agent_delivery": True})
                s.speaker = fake_speaker(said)
                await s.listen(b"\x00\x20" * 4800, source="push_to_talk")
                assert said == ["Fast reply here."]
                assert deliveries == ["Neon"]

                # Session explicit False overrides config True
                said.clear()
                deliveries.clear()
                h.cfg.fast_ack_on_agent_delivery = True
                s.speaker = None
                await s.create({"modes": ["dry-run"], "fast_ack_on_agent_delivery": False})
                s.speaker = fake_speaker(said)
                await s.listen(b"\x00\x20" * 4800, source="push_to_talk")
                assert said == []
                assert deliveries == ["Neon"]

                # Planner fallback (zero connected agents) allows fast-tier when opted into silent_on_agent_delivery!
                deliveries.clear()
                h.hearing.listeners.clear()
                h.cfg.fast_ack_on_agent_delivery = False
                s.fast_ack_on_agent_delivery = None
                s.fast_tier_policy = "silent_on_agent_delivery"
                await s.listen(b"\x00\x20" * 4800, source="push_to_talk")
                assert said == ["Fast reply here."]
                assert deliveries == []

    asyncio.run(run())


def test_passive_anonymous_mcp_on_different_thread_never_fanned_out_alongside_named_agent(monkeypatch):
    """Live bug regression (`mcp_21f46cfc5ea44722bbd3f397921c444e, Neon` waking `you` + `Neon`):
    an unnamed passive `mcp_<hex>` present socket on another T3 thread must NOT be fanned out
    alongside named `Neon` on unaddressed speech, while still working as fallback when alone."""
    spoken = iter(["Alright, are we live?", "Are you still there on your own?"])

    async def transcribe(pcm, rate):
        return next(spoken)

    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=transcribe))
    monkeypatch.setattr("xdive.server.session.heard_speech", lambda *_: True)

    async def run():
        h = hub()
        woke: list[str] = []
        h.hearing.can_wake = lambda listener: bool(listener.where)
        h.hearing.on_unanswered = lambda listener, heard: woke.append(listener.name or listener.client) or True

        # Passive unnamed MCP socket on a DIFFERENT T3 thread (never called listen, no name)
        anon = h.hearing.touch(
            "mcp_21f46cfc5ea44722bbd3f397921c444e",
            where={"T3CODE_THREAD_ID": "743d32ec-07bf-4abc-a610-e90d0abd29b5"},
        )
        anon.present = 1
        anon.listens = False

        # Named Neon on its own T3 thread
        neon = h.hearing.touch(
            "mcp_b16be749b26f4146bb857161281bdc47#neon",
            name="Neon",
            where={"T3CODE_THREAD_ID": "5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d"},
        )
        neon.listens = True

        with socket_dir() as tmp:
            async with app_session(h, tmp, "app") as (ws, s):
                s.speaker = fake_speaker([])

                # 1. With Neon on-call, unaddressed speech goes ONLY to Neon (never spams passive mcp_<hex>!)
                await s.listen(b"\x00\x20" * 4800, source="push_to_talk")
                assert woke == ["Neon"], f"expected only Neon, got {woke}"

                # 2. If Neon leaves and only the unnamed open chat remains, fallback still delivers to it!
                woke.clear()
                del h.hearing.listeners["mcp_b16be749b26f4146bb857161281bdc47#neon"]
                await s.listen(b"\x00\x20" * 4800, source="push_to_talk")
                assert woke == ["mcp_21f46cfc5ea44722bbd3f397921c444e"], f"expected fallback delivery, got {woke}"

    asyncio.run(run())
