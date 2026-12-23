"""Plan 2 Task T1 tests: Open 10-facet ActorProfile, inheritance, deterministic schedules,
0-actor cold-start policy, portable export/import, and non-blocking N×N micro-chimes.
"""

from __future__ import annotations

import json
import subprocess
import sys
import threading
import time
import wave
from datetime import datetime, timezone
from pathlib import Path

import numpy as np
import pytest

_REPO_ROOT = Path(__file__).resolve().parents[1]
_PROFILE_PY = _REPO_ROOT / "tools" / "person-profile" / "do-work" / "python"
_PROFILE_MJS = _REPO_ROOT / "tools" / "person-profile" / "do-work" / "person-profile.mjs"
_LIVE_AUDIO_PY = _REPO_ROOT / "tools" / "capture-and-play-live-audio" / "do-work"

for _p in (_PROFILE_PY, _LIVE_AUDIO_PY):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))

from capture_and_play_live_audio import chimes  # noqa: E402
from person_profile import (  # noqa: E402
    FACET_NAMES,
    default_profile,
    evaluate_availability,
    export_portable,
    import_portable,
    load_schema,
    load_starter_packs,
    resolve_cold_start_policy,
    resolve_profile,
    validate_actor_profile,
)


# ---------------------------------------------------------------- 1. Open 10-Facet Schema & Actor Symmetry


def test_turn1_starter_profile_has_all_10_facets_and_actor_symmetry():
    schema = load_schema()
    packs = load_starter_packs()
    assert len(FACET_NAMES) == 10
    assert set(schema["profile_facets"]) == set(FACET_NAMES)
    assert "base:default" in packs["bases"]

    human = default_profile("human:alex", "Alex", "human")
    coworker = default_profile("coworker:sam", "Sam", "coworker")
    ai = default_profile("ai:builder", "Builder", "ai")
    raccoon = default_profile("raccoon:bandit", "Bandit", "raccoon")

    for prof in (human, coworker, ai, raccoon):
        check = validate_actor_profile(prof)
        assert check["valid"] is True, check
        for facet in FACET_NAMES:
            assert facet in prof, f"missing facet {facet}"
        assert sorted(prof.keys()) == sorted(human.keys())


def test_forbidden_keys_rejected_fail_closed():
    bad = default_profile("human:alex", "Alex")
    bad["trigger_bindings"].append(
        {
            "id": "bad:shell",
            "modality": "hotkey",
            "match": {"shortcut": "⌘K"},
            "operations": [{"op": "noop", "shell": "rm -rf /"}],
            "scope": "self",
            "require_speaker_match": False,
            "enabled": True,
        }
    )
    check = validate_actor_profile(bad)
    assert check["valid"] is False
    assert any("shell" in err for err in check["errors"])

    with pytest.raises(ValueError, match="Forbidden key"):
        resolve_profile(bad)


# ---------------------------------------------------------------- 2. Base -> Extends -> Overlays -> Auto-Overlay


def test_profile_inheritance_overlays_keyed_merges_and_cycle_detection():
    store = {
        "team:platform": {
            "profile_id": "team:platform",
            "naming_and_presence": {
                "naming_style": "human_names",
                "working_window_s": 600,
            },
            "trigger_bindings": [
                {
                    "id": "voice:undock",
                    "modality": "voice_phrase",
                    "match": {"phrase": "pop out"},
                    "operations": [{"op": "surface_undock", "args": {"animate": True}}],
                    "scope": "self",
                    "require_speaker_match": True,
                    "enabled": True,
                },
                {
                    "id": "gesture:open-palm-stop",
                    "$delete": True,
                },
                {
                    "id": "midi:deploy",
                    "modality": "midi_cc",
                    "match": {"channel": 1, "cc": 64},
                    "operations": [{"op": "run_checks"}, {"op": "notify_party"}],
                    "scope": "workspace",
                    "require_speaker_match": False,
                    "enabled": True,
                },
            ],
            "chimes_and_audio": {
                "matrix": [
                    {
                        "id": "team:ci",
                        "actor": "group:ci",
                        "event": "build_green",
                        "sound": "chime:rising-third",
                        "volume": 0.7,
                    }
                ]
            },
        },
        "human:maya": {
            "profile_id": "human:maya",
            "identity": {
                "actor_id": "human:maya",
                "display_name": "Maya Chen",
                "actor_kind": "human",
                "timezone": "America/Chicago",
            },
            "inheritance": {
                "extends": ["team:platform"],
                "overlay_order": ["overlay:work"],
            },
            "cold_start_dispatch": {
                "on_zero_actors": "spawn_default",
                "preferred_harness": "local-runner",
                "model_cascade": ["small-local", "mid-cloud", "deep-reasoner"],
                "default_target_scope": "current_repo",
            },
        },
        "cycle:a": {"profile_id": "cycle:a", "inheritance": {"extends": ["cycle:b"]}},
        "cycle:b": {"profile_id": "cycle:b", "inheritance": {"extends": ["cycle:a"]}},
    }

    resolved = resolve_profile(
        "human:maya",
        overlays=[{"overlay_id": "inline:custom", "naming_and_presence": {"hide_idle_processes": True}}],
        context={"in_meeting": False},
        store=store,
        now_dt="2026-12-21T15:00:00Z",
    )
    assert resolved["_resolved"]["source_chain"] == ["base:default", "team:platform", "human:maya"]
    assert resolved["_resolved"]["applied_overlays"] == ["overlay:work", "inline:custom"]
    assert resolved["identity"]["display_name"] == "Maya Chen"
    # overlay:work sets role_first over team:platform's human_names while preserving working_window_s=600
    assert resolved["naming_and_presence"]["naming_style"] == "role_first"
    assert resolved["naming_and_presence"]["working_window_s"] == 600

    trig_by_id = {t["id"]: t for t in resolved["trigger_bindings"]}
    assert "gesture:open-palm-stop" not in trig_by_id
    assert trig_by_id["voice:undock"]["match"]["phrase"] == "pop out"
    assert trig_by_id["midi:deploy"]["modality"] == "midi_cc"
    assert len(trig_by_id["midi:deploy"]["operations"]) == 2

    # Schedule-triggered auto-overlay: cafe context flips chimes off, locks party, hides floating overlays!
    cafe_resolved = resolve_profile(
        "human:maya",
        context={"location": "cafe"},
        store=store,
        now_dt="2026-12-21T15:00:00Z",
    )
    assert "overlay:cafe" in cafe_resolved["_resolved"]["schedule_overlays"]
    assert cafe_resolved["chimes_and_audio"]["enabled"] is False
    assert cafe_resolved["safety_and_privacy"]["party_default_state"] == "lock"
    assert cafe_resolved["spatial_chrome"]["hide_floating_overlays"] is True

    # Cycle detection fails closed
    with pytest.raises(ValueError, match="cycle"):
        resolve_profile("cycle:a", store=store)


def test_infinite_open_triggers_scale_and_resolution_speed():
    custom_triggers = [
        {
            "id": f"custom:trig-{i}",
            "modality": f"custom_modality_{i % 17}",
            "match": {"token": f"k-{i}"},
            "operations": [{"op": "macro_step_1", "args": {"idx": i}}, {"op": "macro_step_2"}],
            "scope": "workspace",
            "require_speaker_match": bool(i % 2 == 0),
            "enabled": True,
        }
        for i in range(1000)
    ]
    prof = default_profile("human:power", "Power User", overrides={"trigger_bindings": custom_triggers})
    assert validate_actor_profile(prof)["valid"] is True

    # Warm mtime cache, then verify single resolve stays fast
    resolve_profile("base:default", context={"in_meeting": False}, now_dt="2026-12-21T15:00:00Z")
    t0 = time.perf_counter()
    res = resolve_profile(
        "base:default", overlays=["overlay:work"], context={"in_meeting": False}, now_dt="2026-12-21T15:00:00Z"
    )
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    assert res["_resolved"]["availability"]["state"] == "open"
    assert elapsed_ms < 5.0, f"resolve_profile took {elapsed_ms:.3f}ms"


# ---------------------------------------------------------------- 3. 0-Actor Cold-Start Policy


def test_zero_actor_cold_start_dispatch_policy():
    resolved = resolve_profile(
        default_profile(
            "human:alex",
            "Alex",
            overrides={
                "cold_start_dispatch": {
                    "on_zero_actors": "spawn_default",
                    "preferred_harness": "fast-cli",
                    "model_cascade": ["local-small", "cloud-balanced"],
                    "default_target_scope": "active_project",
                    "max_auto_spawn": 2,
                }
            },
        ),
        now_dt="2026-12-21T15:00:00Z",
    )

    zero_policy = resolve_cold_start_policy(resolved, active_actor_count=0)
    assert zero_policy["should_dispatch"] is True
    assert zero_policy["on_zero_actors"] == "spawn_default"
    assert zero_policy["preferred_harness"] == "fast-cli"
    assert zero_policy["model_cascade"] == ["local-small", "cloud-balanced"]
    assert zero_policy["default_target_scope"] == "active_project"
    assert zero_policy["max_auto_spawn"] == 2

    active_policy = resolve_cold_start_policy(resolved, active_actor_count=3)
    assert active_policy["should_dispatch"] is False

    resolved["cold_start_dispatch"]["on_zero_actors"] = "noop"
    noop_policy = resolve_cold_start_policy(resolved, active_actor_count=0)
    assert noop_policy["should_dispatch"] is False


# ---------------------------------------------------------------- 4. Deterministic Schedule Evaluator


def test_schedule_evaluator_overlap_priority_timezones_recurrence_and_context():
    schedules = [
        {
            "id": "open-office-hours",
            "state": "open",
            "recurrence": "weekdays",
            "start": "09:00",
            "end": "17:00",
            "timezone": "America/Chicago",
            "overlays": ["overlay:work"],
        },
        {
            "id": "lunch-knock",
            "state": "knock",
            "recurrence": "weekdays",
            "start": "12:00",
            "end": "13:00",
            "timezone": "America/Chicago",
        },
        {
            "id": "meeting-dnd",
            "state": "dnd",
            "when": {"in_meeting": True},
            "overlays": ["overlay:quiet"],
        },
        {
            "id": "streaming-lock",
            "state": "lock",
            "when": {"streaming": True},
            "overlays": ["overlay:streaming"],
        },
        {
            "id": "overnight-weekday-dnd",
            "state": "dnd",
            "recurrence": "weekdays",
            "start": "22:00",
            "end": "07:00",
            "timezone": "America/Chicago",
            "overlays": ["overlay:quiet"],
        },
        {
            "id": "mwf-standup",
            "state": "dnd",
            "recurrence": "custom",
            "days": ["mon", "wed", "fri"],
            "start": "09:30",
            "end": "10:00",
            "timezone": "America/Chicago",
        },
        {
            "id": "holiday-ooo",
            "state": "dnd",
            "recurrence": "date_range",
            "start_date": "2026-12-24",
            "end_date": "2026-12-26",
            "timezone": "America/Chicago",
            "overlays": ["overlay:quiet"],
        },
        {
            "id": "disabled-lock",
            "enabled": False,
            "state": "lock",
            "recurrence": "daily",
            "start": "00:00",
            "end": "24:00",
        },
    ]

    # Monday 2026-12-21 12:30 America/Chicago (UTC-6 => 18:30Z):
    # Matches open-office-hours (open) + lunch-knock (knock) -> knock wins over open!
    mon_lunch = datetime(2026, 12, 21, 18, 30, tzinfo=timezone.utc)
    ev1 = evaluate_availability(schedules, mon_lunch, context={})
    assert ev1["state"] == "knock"
    assert ev1["allow_chimes"] is True
    assert ev1["allow_screen_drops"] is False
    assert ev1["default_drop_channel"] == "knock_prompt"
    assert [r["id"] for r in ev1["active_rules"]] == ["lunch-knock", "open-office-hours"]

    # Add in_meeting=True -> dnd beats knock & open!
    ev2 = evaluate_availability(schedules, mon_lunch, context={"in_meeting": True})
    assert ev2["state"] == "dnd"
    assert ev2["allow_chimes"] is False
    assert ev2["allow_screen_drops"] is False
    assert ev2["active_overlays"] == ["overlay:work", "overlay:quiet"]

    # Add streaming=True too -> lock beats dnd > knock > open!
    ev3 = evaluate_availability(schedules, mon_lunch, context={"in_meeting": True, "streaming": True})
    assert ev3["state"] == "lock"
    assert ev3["allow_chimes"] is False
    assert ev3["allow_screen_drops"] is False
    # Highest-priority overlay appears last so it wins on merge
    assert ev3["active_overlays"][-1] == "overlay:streaming"

    # Custom days (Mon/Wed/Fri 09:45 Chicago = 15:45Z): Monday matches, Tuesday does not
    mon_standup = datetime(2026, 12, 21, 15, 45, tzinfo=timezone.utc)
    tue_same = datetime(2026, 12, 22, 15, 45, tzinfo=timezone.utc)
    assert evaluate_availability(schedules, mon_standup)["state"] == "dnd"
    assert evaluate_availability(schedules, tue_same)["state"] == "open"
    assert evaluate_availability(schedules, tue_same)["allow_screen_drops"] is True

    # Overnight wrap-around: Friday 2026-12-18 22:00 -> Saturday 2026-12-19 02:00 Chicago (08:00Z)
    # Saturday 02:00 Chicago belongs to Friday's overnight weekday window -> dnd!
    sat_early = datetime(2026, 12, 19, 8, 0, tzinfo=timezone.utc)
    assert evaluate_availability(schedules, sat_early)["state"] == "dnd"
    # Sunday 02:00 Chicago (2026-12-20 08:00Z) belongs to Saturday (weekend) -> NOT weekday -> open!
    sun_early = datetime(2026, 12, 20, 8, 0, tzinfo=timezone.utc)
    assert evaluate_availability(schedules, sun_early)["state"] == "open"

    # Date range holiday OOO (Dec 25 noon Chicago = 18:00Z)
    xmas = datetime(2026, 12, 25, 18, 0, tzinfo=timezone.utc)
    assert evaluate_availability(schedules, xmas)["state"] == "dnd"

    # Nested context & predicate operators
    pred_rules = [
        {
            "id": "deep-focus-load",
            "state": "dnd",
            "when": {
                "calendar.busy": True,
                "location": {"in": ["cafe", "library"]},
                "focus_score": {"gte": 0.8},
            },
        }
    ]
    assert (
        evaluate_availability(
            pred_rules,
            mon_lunch,
            context={"calendar": {"busy": True}, "location": "cafe", "focus_score": 0.9},
        )["state"]
        == "dnd"
    )
    assert (
        evaluate_availability(
            pred_rules,
            mon_lunch,
            context={"calendar": {"busy": True}, "location": "home", "focus_score": 0.9},
        )["state"]
        == "open"
    )


# ---------------------------------------------------------------- 5. N×N Micro-Chimes, Synthesis & DND Suppression


def test_nxn_chime_resolution_specificity_and_nested_matrix():
    profile_chimes = {
        "enabled": True,
        "master_volume": 0.8,
        "default_sound": "chime:subtle-tick",
        "matrix": [
            {"actor": "*", "event": "task_completed", "sound": "chime:soft-marimba", "volume": 0.5},
            {"actor": "group:builders", "event": "task_completed", "sound": "chime:rising-third", "volume": 0.75},
            {
                "actor": "ai:deploy-bot",
                "event": "task_completed",
                "sound": "chime:gentle-bell",
                "volume": 1.0,
                "pan": 0.6,
            },
            {"actor": "ai:noisy-bot", "event": "*", "sound": "silent"},
        ],
    }

    # Exact (actor, event) beats group & wildcard
    r_exact = chimes.resolve_chime(
        "ai:deploy-bot",
        "task_completed",
        profile_chimes,
        {"state": "open", "allow_chimes": True},
        actor_groups=["group:builders"],
    )
    assert r_exact["should_play"] is True
    assert r_exact["sound_ref"] == "chime:gentle-bell"
    assert r_exact["volume"] == pytest.approx(0.8, abs=1e-4)
    assert r_exact["pan"] == pytest.approx(0.6, abs=1e-4)

    # Group beats wildcard
    r_group = chimes.resolve_chime(
        "ai:other-builder",
        "task_completed",
        profile_chimes,
        {"state": "open", "allow_chimes": True},
        actor_groups=["group:builders"],
    )
    assert r_group["sound_ref"] == "chime:rising-third"

    # Wildcard (actor="*", event="task_completed")
    r_wild = chimes.resolve_chime(
        "human:friend", "task_completed", profile_chimes, {"state": "open", "allow_chimes": True}
    )
    assert r_wild["sound_ref"] == "chime:soft-marimba"

    # Explicit silent rule on (actor, "*")
    r_silent = chimes.resolve_chime(
        "ai:noisy-bot", "custom_ping", profile_chimes, {"state": "open", "allow_chimes": True}
    )
    assert r_silent["should_play"] is False
    assert r_silent["reason"] == "silent"

    # Nested dict matrix format also supported cleanly
    nested_cfg = {
        "enabled": True,
        "matrix": {
            "raccoon:bandit": {"snack_found": "chime:water-drop"},
            "*": {"*": "chime:subtle-tick"},
        },
    }
    r_nested = chimes.resolve_chime("raccoon:bandit", "snack_found", nested_cfg)
    assert r_nested["should_play"] is True
    assert r_nested["sound_ref"] == "chime:water-drop"


def test_procedural_chime_synthesis_speed_audio_quality_and_panning():
    catalog = chimes.load_chimes_catalog()
    presets = catalog["presets"]

    # Warm up numpy JIT/caches once
    chimes.synthesize_chime_pcm(presets["chime:soft-marimba"], sample_rate=24000, volume=0.55)

    for sound_id, spec in presets.items():
        if spec.get("kind") != "procedural":
            continue
        t0 = time.perf_counter()
        pcm, rate, channels = chimes.synthesize_chime_pcm(spec, sample_rate=24000, volume=0.55)
        synth_ms = (time.perf_counter() - t0) * 1000.0
        assert synth_ms < 2.0, f"{sound_id} synthesis took {synth_ms:.3f}ms (budget <2ms)"
        assert rate == 24000
        assert channels == 1
        assert len(pcm) > 0 and len(pcm) % 2 == 0
        samples = np.frombuffer(pcm, dtype="<i2")
        assert int(np.max(np.abs(samples))) > 500  # audible non-silent waveform

        # Valid WAV encoding
        wav_bytes = chimes.encode_wav_bytes(pcm, rate, channels)
        assert wav_bytes[:4] == b"RIFF"

    # Stereo panning: pan=-0.9 puts energy predominantly in left channel, pan=+0.9 in right channel
    pcm_left, _, ch_l = chimes.synthesize_chime_pcm(presets["chime:gentle-bell"], pan=-0.9)
    assert ch_l == 2
    arr_l = np.frombuffer(pcm_left, dtype="<i2").reshape(-1, 2).astype(np.float64)
    assert float(np.mean(arr_l[:, 0] ** 2)) > float(np.mean(arr_l[:, 1] ** 2)) * 5.0

    pcm_right, _, ch_r = chimes.synthesize_chime_pcm(presets["chime:gentle-bell"], pan=0.9)
    assert ch_r == 2
    arr_r = np.frombuffer(pcm_right, dtype="<i2").reshape(-1, 2).astype(np.float64)
    assert float(np.mean(arr_r[:, 1] ** 2)) > float(np.mean(arr_r[:, 0] ** 2)) * 5.0


def test_nonblocking_chime_player_dnd_suppression_custom_files_and_generator_hooks(tmp_path: Path):
    played: list[dict] = []
    played_event = threading.Event()

    def slow_backend(item: dict) -> dict:
        time.sleep(0.08)  # Simulate audio playback duration
        played.append(item)
        played_event.set()
        return {"played": True, "backend": "test"}

    # Prepare custom WAV file and custom MP3 placeholder file
    custom_wav = tmp_path / "custom-ding.wav"
    pcm_raw, sr, ch = chimes.synthesize_chime_pcm(chimes.load_chimes_catalog()["presets"]["chime:subtle-tick"])
    with wave.open(str(custom_wav), "wb") as wf:
        wf.setnchannels(ch)
        wf.setsampwidth(2)
        wf.setframerate(sr)
        wf.writeframes(pcm_raw)
    custom_mp3 = tmp_path / "custom-alert.mp3"
    custom_mp3.write_bytes(b"ID3-fake-mp3-header-for-dispatch-test")

    gen_calls: list[dict] = []

    def fake_diffusers_generator(recipe: dict) -> tuple[bytes, int, int]:
        gen_calls.append(recipe)
        return pcm_raw, sr, ch

    profile = resolve_profile(
        default_profile(
            "human:alex",
            "Alex",
            overrides={
                "chimes_and_audio": {
                    "matrix": [
                        {"id": "wav-rule", "actor": "ai:wav-agent", "event": "done", "sound": custom_wav.as_uri()},
                        {"id": "mp3-rule", "actor": "ai:mp3-agent", "event": "done", "sound": str(custom_mp3)},
                        {
                            "id": "gen-rule",
                            "actor": "ai:synth-agent",
                            "event": "done",
                            "generate_recipe": {
                                "engine": "diffusers-audio",
                                "prompt": "warm wooden marimba micro chime",
                                "duration_s": 0.35,
                                "fallback_sound": "chime:soft-marimba",
                            },
                        },
                        {
                            "id": "gen-fallback-rule",
                            "actor": "ai:fallback-agent",
                            "event": "done",
                            "generate_recipe": {
                                "engine": "unregistered-engine",
                                "prompt": "glass harp",
                                "fallback_sound": "chime:gentle-bell",
                            },
                        },
                    ]
                }
            },
        ),
        context={"in_meeting": False},
        now_dt="2026-12-21T15:00:00Z",
    )
    avail_open = profile["_resolved"]["availability"]
    assert avail_open["allow_chimes"] is True

    player = chimes.ChimePlayer(
        playback_backend=slow_backend,
        generator_hooks={"diffusers-audio": fake_diffusers_generator},
    )
    try:
        # 1. Non-blocking fire returns far faster than the 80ms backend duration
        t0 = time.perf_counter()
        res_proc = player.play_for_event("ai:builder", "task_completed", profile["chimes_and_audio"], avail_open)
        call_ms = (time.perf_counter() - t0) * 1000.0
        assert res_proc["should_play"] is True
        assert res_proc["queued"] is True
        assert res_proc["pcm_bytes"] > 0
        assert call_ms < 25.0, f"play_for_event blocked caller for {call_ms:.2f}ms"

        # 2. Custom WAV URI and MP3 file dispatch
        res_wav = player.play_for_event("ai:wav-agent", "done", profile["chimes_and_audio"], avail_open)
        assert res_wav["sound_kind"] == "file"
        assert res_wav["file_path"] == str(custom_wav.resolve())

        res_mp3 = player.play_for_event("ai:mp3-agent", "done", profile["chimes_and_audio"], avail_open)
        assert res_mp3["sound_kind"] == "file"
        assert res_mp3["file_path"] == str(custom_mp3.resolve())

        # 3. Sound-generation recipe invokes hook once and caches second call
        res_gen1 = player.play_for_event("ai:synth-agent", "done", profile["chimes_and_audio"], avail_open)
        res_gen2 = player.play_for_event("ai:synth-agent", "done", profile["chimes_and_audio"], avail_open)
        assert res_gen1["sound_kind"] == "generate"
        assert res_gen1["cache_hit"] is False
        assert res_gen2["cache_hit"] is True
        assert len(gen_calls) == 1

        # 4. Unregistered generator engine falls back cleanly to procedural preset
        res_fb = player.play_for_event("ai:fallback-agent", "done", profile["chimes_and_audio"], avail_open)
        assert res_fb["queued"] is True
        assert res_fb["materialized_kind"] == "procedural"
        assert res_fb["fallback_from"] == "generate:unregistered-engine"

        assert player.wait_idle(timeout=2.0) is True
        assert len(played) == 6

        # 5. DND suppression from live schedule evaluation -> NEVER queues or calls backend!
        dnd_profile = resolve_profile(profile, context={"in_meeting": True}, now_dt="2026-12-21T15:00:00Z")
        avail_dnd = dnd_profile["_resolved"]["availability"]
        assert avail_dnd["state"] == "dnd"
        assert avail_dnd["allow_chimes"] is False

        before_count = len(played)
        res_suppressed = player.play_for_event("ai:builder", "task_completed", profile["chimes_and_audio"], avail_dnd)
        assert res_suppressed["should_play"] is False
        assert res_suppressed["queued"] is False
        assert res_suppressed["reason"] == "availability_suppressed"
        assert player.wait_idle(timeout=1.0) is True
        assert len(played) == before_count
    finally:
        player.close()


# ---------------------------------------------------------------- 6. Portable Export / Import


def test_portable_export_import_full_partial_and_tamper_detection():
    source = default_profile(
        "human:alex",
        "Alex",
        overrides={
            "trigger_bindings": [
                {
                    "id": "voice:ship-it",
                    "modality": "voice_phrase",
                    "match": {"phrase": "ship it"},
                    "operations": [{"op": "deploy_preview"}],
                    "scope": "workspace",
                    "require_speaker_match": True,
                    "enabled": True,
                }
            ],
            "chimes_and_audio": {
                "matrix": [{"id": "ship-chime", "actor": "*", "event": "deployed", "sound": "chime:rising-third"}]
            },
        },
    )

    # Full round-trip
    full_bundle = export_portable(source)
    assert full_bundle["format"] == "actor-profile-portable"
    assert full_bundle["digest"].startswith("sha256:")
    imported_full = import_portable(full_bundle)
    assert imported_full["identity"]["actor_id"] == "human:alex"
    assert any(t["id"] == "voice:ship-it" for t in imported_full["trigger_bindings"])

    # Partial facet pack shared onto another actor (coworker/raccoon) preserves recipient identity
    pack_bundle = export_portable(source, facets=["trigger_bindings", "chimes_and_audio"])
    assert pack_bundle["facet_keys"] == ["chimes_and_audio", "trigger_bindings"]
    coworker = default_profile("coworker:taylor", "Taylor", "coworker")
    merged = import_portable(pack_bundle, target_profile=coworker, mode="merge")
    assert merged["identity"]["actor_id"] == "coworker:taylor"
    assert merged["identity"]["display_name"] == "Taylor"
    assert any(t["id"] == "voice:ship-it" for t in merged["trigger_bindings"])
    assert any(r.get("id") == "ship-chime" for r in merged["chimes_and_audio"]["matrix"])

    # Tampered digest fails closed
    tampered = json.loads(json.dumps(pack_bundle))
    tampered["facets"]["trigger_bindings"].append({"id": "injected"})
    with pytest.raises(ValueError, match="digest mismatch"):
        import_portable(tampered)


# ---------------------------------------------------------------- 7. Node ESM Parity & Zero Tool Taint Guard


def test_node_cli_parity_for_resolve_schedules_and_portable_export():
    def run_node(payload: dict) -> dict:
        proc = subprocess.run(
            ["node", str(_PROFILE_MJS)],
            input=json.dumps(payload),
            capture_output=True,
            text=True,
            check=True,
            timeout=5.0,
        )
        out = json.loads(proc.stdout)
        assert "error" not in out, out
        return out["result"]

    # Create open actor kind ("raccoon") with all 10 facets
    created = run_node({"verb": "create", "display_name": "Bandit", "actor_kind": "raccoon"})
    prof = created["profile"]
    assert prof["actor_kind"] == "raccoon"
    for facet in FACET_NAMES:
        assert facet in prof

    # Resolve with streaming context -> lock + overlay:streaming
    resolved = run_node(
        {
            "verb": "resolve",
            "profile": prof,
            "context": {"streaming": True},
            "now_dt": "2026-12-21T18:30:00Z",
        }
    )["profile"]
    assert resolved["_resolved"]["availability"]["state"] == "lock"
    assert resolved["_resolved"]["availability"]["allow_chimes"] is False
    assert resolved["chimes_and_audio"]["enabled"] is False

    # Portable export + import round-trip in Node CLI
    bundle = run_node({"verb": "export-portable", "profile": prof, "facets": ["trigger_bindings"]})["bundle"]
    reimported = run_node({"verb": "import-portable", "bundle": bundle})["profile"]
    assert len(reimported["trigger_bindings"]) >= 6


def test_zero_tool_taint_in_person_profile_and_chimes():
    target_files = [
        *(_REPO_ROOT / "tools" / "person-profile").rglob("*.py"),
        *(_REPO_ROOT / "tools" / "person-profile").rglob("*.mjs"),
        *(_REPO_ROOT / "tools" / "person-profile").rglob("*.json"),
        _REPO_ROOT / "tools" / "capture-and-play-live-audio" / "read-data" / "chimes.json",
        _REPO_ROOT / "tools" / "capture-and-play-live-audio" / "do-work" / "capture_and_play_live_audio" / "chimes.py",
    ]
    assert len(target_files) >= 8
    for path in target_files:
        text = path.read_text(encoding="utf-8").lower()
        assert "xdive" not in text, f"tool taint ('xdive') found in {path}"
        assert "jibran" not in text, f"tool taint ('jibran') found in {path}"
        assert "enum triggerkind" not in text, f"closed enum found in {path}"
        assert "enum soundkind" not in text, f"closed enum found in {path}"
        assert "enum schedulekind" not in text, f"closed enum found in {path}"
