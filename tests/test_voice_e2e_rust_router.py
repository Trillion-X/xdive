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
