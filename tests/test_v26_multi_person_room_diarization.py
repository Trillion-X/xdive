"""V26 Multi-person profiles and room diarization: enrol 4 people with consent, label multi-speaker room,
keep unnamed cluster as voice-N, explicit merge + ignore readback, and sub-1 ms benchmark (Swarm #95 Wave 4).
"""

from __future__ import annotations

import importlib.util
import math
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "know-who-is-in-this" / "do-work" / "room_diarization.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v26_room_diarization", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


rd = _load_mod()


def _basis_vec(slot: int, *, dim: int = 256, noise: float = 0.0) -> list[float]:
    """Orthogonal 256-dim voice embedding per speaker slot (block of 32 dims) with small optional perturbation."""
    v = [0.0] * dim
    start = (slot * 32) % dim
    for i in range(32):
        v[start + i] = 1.0 + noise * math.sin(i + slot)
    norm = math.sqrt(sum(x * x for x in v))
    return [x / norm for x in v]


def test_v26_multi_person_enrolment_diarization_merge_and_ignore(tmp_path) -> None:
    # Zero hardcoded person/device names in room_diarization.py
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("jibran", "lisa", "alec", "linda", "airpods", "iphone"):
        assert banned not in src

    store = rd.RoomDiarizationStore(store_dir=tmp_path)

    # Enrolment without consent is strictly refused
    with pytest.raises(rd.who_is_in.Refused):
        store.enrol_person("Person One", [_basis_vec(0)], consent="")

    # Enrol 4 distinct people with explicit consent words
    store.enrol_person("Person One", [_basis_vec(0)], consent="Consented on device", me=True)
    store.enrol_person("Person Two", [_basis_vec(1)], consent="Consented in room")
    store.enrol_person("Person Three", [_basis_vec(2)], consent="Consented in room")
    store.enrol_person("Person Four", [_basis_vec(3)], consent="Consented in room")
    assert len(store.enrolled_people()) == 4

    # Two-person enrolled room + two unnamed speakers (>= 2.5 s so each becomes voice-N)
    segments = [
        {"start": 0.0, "end": 3.0, "text": "Let's review the cut."},
        {"start": 3.2, "end": 6.2, "text": "Looks sharp to me."},
        {"start": 6.5, "end": 9.8, "text": "Who is this new guest?"},
        {"start": 10.0, "end": 13.4, "text": "Background announcement from hallway."},
    ]
    vectors = [
        _basis_vec(0, noise=0.04),  # Person One
        _basis_vec(1, noise=0.04),  # Person Two
        _basis_vec(4, noise=0.02),  # Unknown -> voice-1
        _basis_vec(5, noise=0.02),  # Unknown -> voice-2
    ]
    res = store.diarize_room(segments, vectors)
    assert len(res["turns"]) == 4
    assert res["turns"][0]["who"] == "Person One" and res["turns"][0]["me"] is True
    assert res["turns"][1]["who"] == "Person Two" and res["turns"][1]["me"] is False
    assert res["turns"][2]["voice"] == "voice-1" and res["turns"][2]["person"] is None
    assert res["turns"][3]["voice"] == "voice-2" and res["turns"][3]["person"] is None

    # Merge voice-1 into a newly named person with consent & read back
    merged = store.merge_cluster_into_person("voice-1", "Person Five", consent="Named after review")
    assert merged["voice_id"] == "voice-1"
    assert merged["merged_into_person"] == "person-five"

    # Ignore voice-2 & read back
    ignored = store.ignore_cluster("voice-2", reason="hallway_tv")
    assert ignored["voice_id"] == "voice-2"
    assert ignored["reason"] == "hallway_tv"

    # Reload from disk and verify future turns label Person Five and flag voice-2 as ignored
    reloaded = rd.RoomDiarizationStore(store_dir=tmp_path)
    res2 = reloaded.diarize_room(
        [
            {"start": 0.0, "end": 3.0, "text": "Hi again, it is me."},
            {"start": 3.5, "end": 6.5, "text": "Hallway noise again."},
        ],
        [_basis_vec(4, noise=0.03), _basis_vec(5, noise=0.03)],
    )
    assert res2["turns"][0]["who"] == "Person Five"
    assert res2["turns"][0]["ignored"] is False
    assert res2["turns"][1]["voice"] == "voice-2"
    assert res2["turns"][1]["ignored"] is True

    actions = [row["action"] for row in reloaded.audit_rows()]
    assert "merge_into_person" in actions
    assert "ignore" in actions


def test_v26_sub_ms_speaker_matching_benchmark() -> None:
    store = rd.RoomDiarizationStore()
    for slot in range(4):
        store.enrol_person(f"Speaker {slot}", [_basis_vec(slot)], consent="Bench consent", me=(slot == 0))
    prints = list(store.prints.values())
    probe = _basis_vec(1, noise=0.02)

    latencies_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter_ns()
        who, score, unsure = rd.who_is_in.best_of(probe, prints, store.rules)
        latencies_ms.append((time.perf_counter_ns() - t0) / 1_000_000.0)
        assert who is not None and who["id"] == "speaker-1" and score >= 0.99 and not unsure

    latencies_ms.sort()
    p50 = latencies_ms[500]
    p99 = latencies_ms[990]
    mx = latencies_ms[-1]
    print(f"\n[BENCH V26 best_of 4-profile 256-dim 1000-iter] p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 <= 1.0
    assert p99 <= 1.0
