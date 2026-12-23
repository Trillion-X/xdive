"""Tests for V80-21 Personal Profiles, Voice Signature Enrollment, VoiceGate toggle, and fast ReplyPlayback fallback."""

from __future__ import annotations

import asyncio
import base64
import io
import json
import math
import subprocess
import time
import wave
from pathlib import Path

import numpy as np
import pytest

from xdive.audio import reply_playback, voice_gate
from xdive.config import load_config
from xdive.server import Hub


def _unit_vec(axis: int, size: int = 256) -> list[float]:
    vec = [0.0] * size
    vec[axis % size] = 1.0
    return vec


def _make_wav_bytes(seconds: float = 1.5, sample_rate: int = 24000, freq_hz: float = 220.0) -> bytes:
    n = int(seconds * sample_rate)
    t = np.arange(n, dtype=np.float32) / sample_rate
    pcm = (0.35 * np.sin(2.0 * math.pi * freq_hz * t) * 32767.0).astype("<i2")
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm.tobytes())
    return buf.getvalue()


def _make_pcm_bytes(seconds: float = 1.5, sample_rate: int = 24000, freq_hz: float = 180.0) -> bytes:
    n = int(seconds * sample_rate)
    t = np.arange(n, dtype=np.float32) / sample_rate
    return (0.3 * np.sin(2.0 * math.pi * freq_hz * t) * 32767.0).astype("<i2").tobytes()


async def _send_control(hub: Hub, req: dict) -> dict:
    reader = asyncio.StreamReader()
    reader.feed_data(json.dumps(req).encode() + b"\n")
    reader.feed_eof()
    chunks = bytearray()

    class FakeWriter:
        def write(self, data):
            chunks.extend(data)

        async def drain(self):
            pass

        def close(self):
            pass

    await hub.control(reader, FakeWriter())
    return json.loads(bytes(chunks).decode())


class _FakeVoiceSession:
    def __init__(self, prints_path: Path, enabled: bool = True):
        self.logs: list[str] = []
        self.voice_gate = voice_gate.VoiceGate(self.logs.append, enabled=enabled, prints_path=prints_path)
        who_is_in = voice_gate._load(voice_gate.TOOL / "read-data" / "who_is_in.py", "test_v80_21_who_is_in")
        prints = list(voice_gate.read_voice_prints(prints_path).values())
        self.voice_gate._ready = (who_is_in, None, prints)


def _seed_voice_prints(tmp_path: Path) -> Path:
    prints_dir = tmp_path / "people-prints"
    prints_dir.mkdir(parents=True, exist_ok=True)
    voice_path = prints_dir / "voice-print.json"
    face_path = prints_dir / "face-print.json"
    voice_path.write_text(
        json.dumps(
            {
                "alex-mercer": {
                    "person": "alex-mercer",
                    "name": "Alex Mercer",
                    "me": True,
                    "samples": [_unit_vec(0), _unit_vec(0)],
                    "consent": [
                        {"kind": "voice", "said": "Alex enrolled their own voice", "at": "2026-12-03T07:55:56Z"}
                    ],
                },
                "guest-speaker": {
                    "person": "guest-speaker",
                    "name": "Guest Speaker",
                    "me": False,
                    "samples": [_unit_vec(1)],
                    "consent": [{"kind": "voice", "said": "Guest consented", "at": "2026-12-03T08:00:00Z"}],
                },
            }
        ),
        encoding="utf-8",
    )
    face_path.write_text(
        json.dumps(
            {
                "alex-mercer": {
                    "person": "alex-mercer",
                    "name": "Alex Mercer",
                    "me": True,
                    "samples": [[0.1] * 512],
                }
            }
        ),
        encoding="utf-8",
    )
    return voice_path


def test_auto_seed_active_profile_from_voice_print_json(tmp_path: Path):
    voice_path = _seed_voice_prints(tmp_path)
    profiles_path = tmp_path / "actor-profiles.json"

    async def run():
        hub = Hub(cfg=None, profiles_path=profiles_path, voice_prints_path=voice_path)

        # Calling profile_returnable_setups on a brand-new Hub MUST NEVER fail with "(no active profile)"
        setups = await _send_control(hub, {"op": "profile_returnable_setups"})
        assert "error" not in setups, setups
        assert setups["value"]["ok"] is True
        assert setups["value"]["actor_id"] == "human:alex-mercer"
        assert setups["value"]["display_name"] == "Alex Mercer"

        # Calling profiles_list returns full profile summary, setup status, sample count & voice_gate_enabled
        listed = await _send_control(hub, {"op": "profiles_list"})
        assert "error" not in listed, listed
        val = listed["value"]
        assert val["ok"] is True
        assert val["active_profile_id"] == "human:alex-mercer"
        assert val["voice_gate_enabled"] is True
        assert val["voice_samples_count"] == 2
        assert len(val["profiles"]) == 1
        p = val["profiles"][0]
        assert p["name"] == "Alex Mercer"
        assert p["active"] is True
        assert set(p["setups"].keys()) == {"voice_signature", "face_recognition", "silent_speech", "custom_gestures"}
        assert p["setups"]["voice_signature"]["completed"] is True
        assert p["setups"]["voice_signature"]["samples_count"] == 2
        assert p["setups"]["face_recognition"]["completed"] is True
        assert p["setups"]["face_recognition"]["samples_count"] == 1
        assert p["setups"]["custom_gestures"]["count"] >= 5

    asyncio.run(run())


def test_auto_seed_fallback_when_no_voice_print_file_exists(tmp_path: Path):
    missing_prints = tmp_path / "missing" / "voice-print.json"
    profiles_path = tmp_path / "actor-profiles.json"

    async def run():
        hub = Hub(cfg=None, profiles_path=profiles_path, voice_prints_path=missing_prints)
        listed = await _send_control(hub, {"op": "profiles_list"})
        assert "error" not in listed, listed
        assert listed["value"]["active_profile_id"] == "human:primary-profile"
        assert listed["value"]["profiles"][0]["name"] == "Primary Profile"
        assert listed["value"]["voice_samples_count"] == 0

    asyncio.run(run())


def test_profile_create_select_rename_and_persist(tmp_path: Path):
    voice_path = _seed_voice_prints(tmp_path)
    profiles_path = tmp_path / "actor-profiles.json"

    async def run():
        hub = Hub(cfg=None, profiles_path=profiles_path, voice_prints_path=voice_path)
        await _send_control(hub, {"op": "profiles_list"})

        created = await _send_control(hub, {"op": "profile_create", "name": "Sam Rivera"})
        assert "error" not in created, created
        sam_id = created["value"]["id"]
        assert sam_id == "human:sam-rivera"
        assert created["value"]["active_profile_id"] == sam_id

        # Switch back to Alex
        selected = await _send_control(hub, {"op": "profile_select", "id": "human:alex-mercer"})
        assert "error" not in selected, selected
        assert selected["value"]["active_profile_id"] == "human:alex-mercer"

        # Rename Sam's profile
        renamed = await _send_control(hub, {"op": "profile_rename", "id": sam_id, "name": "Sam Studio"})
        assert "error" not in renamed, renamed
        assert renamed["value"]["name"] == "Sam Studio"

        # Reload Hub and confirm persistence
        hub2 = Hub(cfg=None, profiles_path=profiles_path, voice_prints_path=voice_path)
        listed = await _send_control(hub2, {"op": "profiles_list"})
        names = {p["id"]: p["name"] for p in listed["value"]["profiles"]}
        assert listed["value"]["active_profile_id"] == "human:alex-mercer"
        assert names[sam_id] == "Sam Studio"

    asyncio.run(run())


def test_voice_gate_set_toggles_live_and_persists_config(tmp_path: Path):
    voice_path = _seed_voice_prints(tmp_path)
    profiles_path = tmp_path / "actor-profiles.json"
    config_path = tmp_path / "config.toml"
    config_path.write_text('provider = "openai:gpt-6-luna"\n\n[ollama]\nthink = false\n', encoding="utf-8")

    async def run():
        hub = Hub(cfg=None, profiles_path=profiles_path, voice_prints_path=voice_path, config_path=config_path)
        session = _FakeVoiceSession(voice_path, enabled=True)
        hub.sessions.add(session)

        off = await _send_control(hub, {"op": "voice_gate_set", "enabled": False})
        assert "error" not in off, off
        assert off["value"]["enabled"] is False
        assert off["value"]["updated_sessions"] == 1
        assert session.voice_gate.enabled is False
        assert session.voice_gate.start(b"\x00\x00" * 2400) is None

        # Persisted cleanly into config.toml without breaking [ollama] table
        reloaded_cfg = load_config(path=config_path)
        assert reloaded_cfg.voice_gate_enabled is False
        assert reloaded_cfg.provider == "openai:gpt-6-luna"

        # Turn back on live
        on = await _send_control(hub, {"op": "voice_gate_set", "enabled": True})
        assert on["value"]["enabled"] is True
        assert session.voice_gate.enabled is True
        assert load_config(path=config_path).voice_gate_enabled is True

    asyncio.run(run())


def test_profile_voice_enroll_appends_sample_and_reloads_voice_gate_live(tmp_path: Path):
    voice_path = _seed_voice_prints(tmp_path)
    profiles_path = tmp_path / "actor-profiles.json"

    # New microphone produces an embedding along axis 2 (previously rejected as "other" against axis 0!).
    new_mic_vec = _unit_vec(2)

    async def run():
        hub = Hub(cfg=None, profiles_path=profiles_path, voice_prints_path=voice_path)
        hub._voice_embed_fn = lambda samples: np.asarray(new_mic_vec, dtype=np.float64)
        session = _FakeVoiceSession(voice_path, enabled=True)
        hub.sessions.add(session)

        # Before enrolling new mic: axis 2 is rejected as "other"
        who_is_in, _, prints_before = session.voice_gate._ready
        assert who_is_in.judge_me(new_mic_vec, prints_before) == "other"

        # Enroll WAV sample without passing explicit consent -> reuses existing `me` consent!
        wav_b64 = base64.b64encode(_make_wav_bytes(seconds=1.4)).decode("ascii")
        res = await _send_control(
            hub,
            {
                "op": "profile_voice_enroll",
                "wav_b64": wav_b64,
                "harmonic_bands": [0.2, 0.5, 0.8, 0.6, 0.4, 0.3, 0.2],
            },
        )
        assert "error" not in res, res
        val = res["value"]
        assert val["ok"] is True
        assert val["person"] == "alex-mercer"
        assert val["samples_count"] == 3  # 2 prior + 1 new!
        assert val["prior_samples_count"] == 2
        assert val["reloaded_sessions"] == 1
        assert isinstance(val["match_score"], float)

        # Prior samples AND other people in voice-print.json are preserved intact
        saved = json.loads(voice_path.read_text(encoding="utf-8"))
        assert len(saved["alex-mercer"]["samples"]) == 3
        assert "guest-speaker" in saved
        assert len(saved["guest-speaker"]["samples"]) == 1

        # Live VoiceGate reloaded immediately -> BOTH old mic (axis 0) AND new mic (axis 2) now match "me"!
        who_is_in, _, prints_after = session.voice_gate._ready
        assert who_is_in.judge_me(_unit_vec(0), prints_after) == "me"
        assert who_is_in.judge_me(new_mic_vec, prints_after) == "me"
        assert who_is_in.judge_me(_unit_vec(1), prints_after) == "other"

        # Raw PCM16 payload also works with explicit consent
        pcm_b64 = base64.b64encode(_make_pcm_bytes(seconds=1.3, sample_rate=24000)).decode("ascii")
        res2 = await _send_control(
            hub,
            {
                "op": "profile_voice_enroll",
                "pcm_b64": pcm_b64,
                "sample_rate": 24000,
                "consent": "Alex enrolled their headset mic in xdive",
            },
        )
        assert "error" not in res2, res2
        assert res2["value"]["samples_count"] == 4

    asyncio.run(run())


def test_profile_voice_enroll_rejects_short_audio_and_missing_consent(tmp_path: Path):
    voice_path = tmp_path / "people-prints" / "voice-print.json"

    # Brand-new person with no prior consent must supply explicit consent
    wav_bytes = _make_wav_bytes(seconds=1.4, sample_rate=16000)
    with pytest.raises(ValueError, match="agreed"):
        voice_gate.enroll_voice_sample(
            "New Person",
            wav_bytes,
            consent="",
            me=True,
            prints_path=voice_path,
            embed_fn=lambda samples: np.asarray(_unit_vec(4), dtype=np.float64),
        )

    # Recording shorter than 1.0s is refused cleanly
    short_wav = _make_wav_bytes(seconds=0.35, sample_rate=16000)
    with pytest.raises(ValueError, match="too short"):
        voice_gate.enroll_voice_sample(
            "New Person",
            short_wav,
            consent="New Person consented",
            me=True,
            prints_path=voice_path,
            embed_fn=lambda samples: np.asarray(_unit_vec(4), dtype=np.float64),
        )

    # Valid recording with explicit consent succeeds and writes 0600 file in 0700 folder
    out = voice_gate.enroll_voice_sample(
        "New Person",
        wav_bytes,
        consent="New Person consented to enroll voice in xdive",
        me=True,
        prints_path=voice_path,
        embed_fn=lambda samples: np.asarray(_unit_vec(4), dtype=np.float64),
    )
    assert out["ok"] is True
    assert out["embedding_dim"] == 256
    assert out["samples_count"] == 1
    assert out["match_score"] == 1.0
    assert (voice_path.stat().st_mode & 0o777) == 0o600


def test_reply_playback_fast_timeout_and_graceful_local_fallback(tmp_path: Path):
    rows_path = tmp_path / "reply-playback.json"
    captured_timeouts: list[float] = []

    def slow_runner(cmd, input=None, capture_output=True, text=True, timeout=None):
        captured_timeouts.append(timeout)
        raise subprocess.TimeoutExpired(cmd=cmd, timeout=timeout)

    rp = reply_playback.ReplyPlayback(rows_path, node="/usr/bin/false", run=slow_runner)
    assert rp.timeout_s <= 2.0

    started = time.perf_counter()
    touched = rp.touch("mac")
    holder = rp.holder()
    elapsed = time.perf_counter() - started

    assert elapsed < 1.0
    assert captured_timeouts and all(t <= 2.0 for t in captured_timeouts)
    assert touched["ok"] is True
    assert touched["holder"] == "mac"
    assert holder == "mac"

    # Keyed playback also falls back gracefully on timeout
    key0 = rp.add_part("r1", "Hello there")
    assert key0 == 0
    nxt = rp.next_part("r1")
    assert nxt is not None and nxt["text"] == "Hello there"
    acked = rp.ack("r1", 0, "mac")
    assert acked["ok"] is True


def test_tour_items_are_ephemeral_and_stale_tour_items_pruned_on_board_load(tmp_path: Path, monkeypatch):
    from xdive.server import placed_items

    # Pure unit checks on pruning rules
    assert placed_items.is_ephemeral_or_tour_item({"item_id": "tour:active", "persistence": "persistent"}) is True
    assert placed_items.is_ephemeral_or_tour_item({"item_id": "tour:demo", "persistence": "persistent"}) is True
    assert placed_items.is_ephemeral_or_tour_item({"item_id": "tour:demo-card", "persistence": "persistent"}) is True
    assert (
        placed_items.is_ephemeral_or_tour_item(
            {"item_id": "proactive:tour-demo-suggestion", "persistence": "persistent"}
        )
        is True
    )
    assert placed_items.is_ephemeral_or_tour_item({"item_id": "custom:temp", "persistence": "ephemeral"}) is True
    assert placed_items.is_ephemeral_or_tour_item({"item_id": "custom:temp", "persistence": "session"}) is True
    assert placed_items.is_ephemeral_or_tour_item({"item_id": "note:keep-me", "persistence": "persistent"}) is False

    # Stub put_item/export_board/restore_board so test runs cleanly even without external registry checkout
    def fake_put(items, req):
        placed = {
            "item_id": req["item_id"],
            "space": req.get("space", "screen"),
            "kind": req.get("item_kind", "card"),
            "persistence": req.get("persistence", "persistent"),
            "made_by": req.get("made_by", "xdive"),
            "payload": {"text": req.get("text", "")},
        }
        nxt = [it for it in items if it.get("item_id") != placed["item_id"]] + [placed]
        return placed, nxt

    def fake_export(items, meta=None):
        return {"type": "record:screen-board", "items": list(items)}

    def fake_restore(record):
        return list(record.get("items") or [])

    monkeypatch.setattr(placed_items, "put_item", fake_put)
    monkeypatch.setattr(placed_items, "export_board", fake_export)
    monkeypatch.setattr(placed_items, "restore_board", fake_restore)

    board_file = tmp_path / "screen-board.json"
    # Pre-seed stale tour:* items alongside one legitimate persistent user note
    board_file.write_text(
        json.dumps(
            {
                "type": "record:screen-board",
                "items": [
                    {"item_id": "tour:active", "kind": "card", "persistence": "persistent", "made_by": "xdive-guide"},
                    {"item_id": "tour:demo", "kind": "text", "persistence": "persistent", "made_by": "xdive-guide"},
                    {
                        "item_id": "tour:demo-card",
                        "kind": "text",
                        "persistence": "persistent",
                        "made_by": "xdive-guide",
                    },
                    {
                        "item_id": "proactive:tour-demo-suggestion",
                        "kind": "card",
                        "persistence": "persistent",
                        "made_by": "proactive-next-step",
                    },
                    {"item_id": "user:pinned-note", "kind": "text", "persistence": "persistent", "made_by": "person"},
                ],
            }
        ),
        encoding="utf-8",
    )

    # Loading Hub automatically prunes every stale tour:* item and re-saves cleaned board
    hub = Hub(cfg=None, board_path=board_file)
    assert [it["item_id"] for it in hub.placed_items] == ["user:pinned-note"]
    rewritten = json.loads(board_file.read_text(encoding="utf-8"))
    assert [it["item_id"] for it in rewritten["items"]] == ["user:pinned-note"]

    # Rendering active tour + demo cards during a session keeps them ephemeral (never written to screen-board.json)
    async def run():
        tour = {"id": "xdive-quickstart", "title": "Meet xdive"}
        step = {
            "id": "put-persistent-card",
            "title": "2/6",
            "body": "Body",
            "demonstrate": {"kind": "put_demo_note", "item_id": "tour:demo-card", "text": "Demo"},
        }
        placed_active = await hub._render_tour_card(tour, step, {"status": "active"})
        assert placed_active is not None and placed_active["persistence"] == "ephemeral"
        demo_out = await hub._run_tour_demo(step)
        assert demo_out is not None and demo_out["placed"]["persistence"] == "ephemeral"
        proactive_out = await hub._run_tour_demo(
            {"demonstrate": {"kind": "proactive_demo_card", "suggestion_text": "Demo"}}
        )
        assert proactive_out is not None and proactive_out["placed"]["persistence"] == "ephemeral"

        # Live session sees all 4 items, but screen-board.json ONLY persists user:pinned-note!
        assert {it["item_id"] for it in hub.placed_items} == {
            "user:pinned-note",
            "tour:active",
            "tour:demo-card",
            "proactive:tour-demo-suggestion",
        }
        on_disk = json.loads(board_file.read_text(encoding="utf-8"))
        assert [it["item_id"] for it in on_disk["items"]] == ["user:pinned-note"]

        # Restarting Hub sees ONLY user:pinned-note
        hub2 = Hub(cfg=None, board_path=board_file)
        assert [it["item_id"] for it in hub2.placed_items] == ["user:pinned-note"]

    asyncio.run(run())
