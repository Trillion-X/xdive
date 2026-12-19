"""Targeted tests for persistent, deterministic seat names, voices, and avatar seeds across restarts."""

from __future__ import annotations

import json
import re
from pathlib import Path

import pytest

from xdive.server import seats as seats_mod
from xdive.server.hearing import Hearing

# Capture the real `from_config` before conftest's autouse fixture stubs it out for other tests.
_REAL_FROM_CONFIG = seats_mod.from_config


VOICES = [
    {"id": "record:voice:kokoro-af_alloy", "sex": "female"},
    {"id": "record:voice:kokoro-af_aoede", "sex": "female"},
    {"id": "record:voice:kokoro-af_bella", "sex": "female"},
    {"id": "record:voice:clive", "sex": "male"},
    {"id": "record:voice:am_adam", "sex": "male"},
]

FAVORITES = [
    {"name": "Lisa", "sex": "female"},
    {"name": "Cassandra", "sex": "female"},
    {"name": "Jennifer", "sex": "female"},
    {"name": "Robbie", "sex": "male"},
]


def test_seat_persists_name_voice_avatar_seed_across_restarts_and_unifies_client_and_session(tmp_path: Path) -> None:
    store = tmp_path / "seats.json"
    s1 = seats_mod.Seats(store, names=FAVORITES, voices=VOICES)

    # First connection with full session UUID (T3CODE_THREAD_ID)
    assigned = s1.assign("session:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d", provider="t3-code")
    assert assigned["name"] == "Lisa"
    assert assigned["voice"] in {v["id"] for v in VOICES}
    assert len(assigned["avatar_seed"]) == 16

    # Reconnect after restart using client_id `client:t3-neon-5bab9ceb` (no `where` env) -> SAME seat & voice!
    s2 = seats_mod.Seats(store, names=FAVORITES, voices=VOICES)
    via_client = s2.assign("client:t3-neon-5bab9ceb")
    assert via_client["name"] == assigned["name"]
    assert via_client["voice"] == assigned["voice"]
    assert via_client["avatar_seed"] == assigned["avatar_seed"]

    # Reverse order: bare `t3-neon-5bab9ceb` also hits the exact same seat
    via_bare = s2.resolve("t3-neon-5bab9ceb")
    assert via_bare is not None
    assert via_bare["voice"] == assigned["voice"]
    assert len(s2.seats) == 1


def test_legacy_split_seats_json_reconciles_jennifer_and_robbie_to_one_voice(tmp_path: Path) -> None:
    """Reproduces the exact 2026-12-19 ~/.xdive/seats.json bug where session:5bab9ceb-... had Jennifer
    (kokoro-af_bella) and client:t3-neon-5bab9ceb had Robbie (clive British voice)."""
    store = tmp_path / "seats.json"
    store.write_text(
        json.dumps(
            {
                "client:mcp_1": {"name": "Lisa", "voice": "record:voice:kokoro-af_alloy"},
                "session:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d": {
                    "name": "Jennifer",
                    "voice": "record:voice:kokoro-af_bella",
                },
                "client:t3-neon-5bab9ceb": {
                    "name": "Robbie",
                    "voice": "record:voice:clive",
                },
            }
        ),
        encoding="utf-8",
    )

    loaded = seats_mod.Seats(store, names=FAVORITES, voices=VOICES)
    by_session = loaded.assign("session:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d")
    by_client = loaded.assign("client:t3-neon-5bab9ceb")

    assert by_session["voice"] == "record:voice:kokoro-af_bella"
    assert by_client["voice"] == "record:voice:kokoro-af_bella"
    assert by_client["name"] == by_session["name"] == "Jennifer"
    assert by_client["avatar_seed"] == by_session["avatar_seed"]
    assert len(by_client["avatar_seed"]) == 16

    # Disk store is reconciled cleanly to 2 seats (no duplicate split entry)
    on_disk = json.loads(store.read_text(encoding="utf-8"))
    assert "client:t3-neon-5bab9ceb" not in on_disk
    assert on_disk["session:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d"]["voice"] == "record:voice:kokoro-af_bella"
    assert on_disk["client:mcp_1"]["avatar_seed"]


def test_explicit_name_neon_never_overwritten_by_jennifer_favorite(tmp_path: Path) -> None:
    store = tmp_path / "seats.json"
    s1 = seats_mod.Seats(store, names=FAVORITES, voices=VOICES)

    seat = s1.assign("client:t3-neon-5bab9ceb", name="Neon", provider="t3-code")
    assert seat["name"] == "Neon"
    assert seat["voice"] in {v["id"] for v in VOICES}
    first_voice = seat["voice"]
    first_seed = seat["avatar_seed"]

    # Restart and reconnect without passing `name` -> STILL Neon, SAME voice, SAME avatar_seed!
    s2 = seats_mod.Seats(store, names=FAVORITES, voices=VOICES)
    reconnected = s2.assign("session:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d")
    assert reconnected["name"] == "Neon"
    assert reconnected["voice"] == first_voice
    assert reconnected["avatar_seed"] == first_seed

    # Fragment syntax `client:foo#neon` also honors explicit name over favorites
    frag_seat = s2.assign("client:agy-work-1234abcd#Neon")
    assert frag_seat["name"] == "Neon"


def test_from_config_preserves_saved_seats_when_voice_server_is_unavailable_on_restart(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    store = tmp_path / "seats.json"
    names_path = tmp_path / "seat-names.json"
    names_path.write_text(json.dumps({"names": FAVORITES}), encoding="utf-8")
    store.write_text(
        json.dumps(
            {
                "client:t3-neon-5bab9ceb": {
                    "name": "Neon",
                    "voice": "record:voice:kokoro-af_bella",
                    "avatar_seed": "1122334455667788",
                    "name_source": "explicit",
                }
            }
        ),
        encoding="utf-8",
    )

    # Simulate voice-local not ready yet at startup
    ready = {"up": False}

    def fake_load_voices(base_url: str) -> list[dict]:
        if not ready["up"]:
            raise ConnectionRefusedError("voice-local still booting")
        return list(VOICES)

    monkeypatch.setattr(seats_mod, "load_voices", fake_load_voices)

    # Must NOT return None on restart; saved seat voice still resolves immediately!
    seats = _REAL_FROM_CONFIG("http://127.0.0.1:8179", names_path=names_path, store=store)
    assert seats is not None
    existing = seats.assign("client:t3-neon-5bab9ceb")
    assert existing["name"] == "Neon"
    assert existing["voice"] == "record:voice:kokoro-af_bella"
    assert existing["avatar_seed"] == "1122334455667788"

    # Once voice-local finishes booting, lazy voice_loader populates voices for brand-new seats
    ready["up"] = True
    brand_new = seats.assign("client:claude-second-99aabbcc")
    assert brand_new["voice"] in {v["id"] for v in VOICES}
    assert brand_new["avatar_seed"] != existing["avatar_seed"]


def test_hearing_voice_for_never_alternates_voice_across_restart_and_say(tmp_path: Path) -> None:
    store = tmp_path / "seats.json"

    # Run 1: t3-neon-5bab9ceb connects with T3CODE_THREAD_ID and gets a seat
    s1 = seats_mod.Seats(store, names=FAVORITES, voices=VOICES)
    h1 = Hearing(seats=s1)
    h1.touch(
        "t3-neon-5bab9ceb",
        kind="t3-code",
        where={"T3CODE_THREAD_ID": "5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d"},
    )
    v1 = h1.voice_for("t3-neon-5bab9ceb")
    assert v1 in {v["id"] for v in VOICES}

    # Run 2 (restart): client calls `act` `say` without `where` -> MUST get exact same voice v1!
    s2 = seats_mod.Seats(store, names=FAVORITES, voices=VOICES)
    h2 = Hearing(seats=s2)
    h2.touch("t3-neon-5bab9ceb", kind="t3-code")
    v2 = h2.voice_for("t3-neon-5bab9ceb")
    assert v2 == v1

    # Run 3 (restart with voice-local momentarily down): STILL returns v1, never None/British fallback!
    s3 = seats_mod.Seats(store, names=FAVORITES, voices=[])
    h3 = Hearing(seats=s3)
    h3.touch("t3-neon-5bab9ceb", kind="t3-code")
    v3 = h3.voice_for("t3-neon-5bab9ceb")
    assert v3 == v1


def test_unlimited_generative_call_names_beyond_250_seats_with_distinct_avatar_seeds(tmp_path: Path) -> None:
    store = tmp_path / "seats.json"
    seats = seats_mod.Seats(store, names=FAVORITES, voices=VOICES)
    hex_like = re.compile(r"^[0-9a-fA-F]{6,}$")
    seen_names: set[str] = set()
    seen_seeds: set[str] = set()

    for i in range(260):
        seat = seats.assign(f"session:actor-{i:04d}", hint=f"agent session {i:04x}bit")
        assert seat["name"].isalpha()
        assert not hex_like.match(seat["name"])
        assert seat["name"].casefold() not in seen_names
        assert seat["avatar_seed"] not in seen_seeds
        seen_names.add(seat["name"].casefold())
        seen_seeds.add(seat["avatar_seed"])
        assert seat["voice"] in {v["id"] for v in VOICES}

    assert len(seen_names) == 260
    assert len(seen_seeds) == 260
