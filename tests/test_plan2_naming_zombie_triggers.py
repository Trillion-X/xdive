"""Plan 2 Task T3 tests:
1. Readable Role-First / Human Naming (`tools/give-each-ai-a-name-and-voice`)
2. Strict Activity Truth / Idle Zombie Terminal Filter (`tools/actor-rows-from-ai-sessions`)
3. Open Profile `SignalEvent -> OperationSpec[]` Trigger Matching (`tools/talk-to-my-ais-by-voice`)
4. Zero `$HOME` build-path leaks in all 3 Rust release `.dylib`s & zero tool taint.
"""

from __future__ import annotations

import importlib.util
import json
import sys
import time
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
TOOLS_DIR = REPO_ROOT / "tools"
SEATS_TOOL = TOOLS_DIR / "give-each-ai-a-name-and-voice"
ACTORS_TOOL = TOOLS_DIR / "actor-rows-from-ai-sessions"
VOICE_TOOL = TOOLS_DIR / "talk-to-my-ais-by-voice"


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


SEATS_MOD = _load_module("plan2_t3_seats", SEATS_TOOL / "do-work" / "seats.py")
ACTORS_MOD = _load_module("plan2_t3_local_actors", ACTORS_TOOL / "do-work" / "local_actors.py")

sys.path.insert(0, str(VOICE_TOOL / "do-work" / "python"))
from voice_turn.server import turn_router as TURN_ROUTER  # noqa: E402


VOICES = [
    {"id": "record:voice:v1", "sex": "female"},
    {"id": "record:voice:v2", "sex": "male"},
    {"id": "record:voice:v3", "sex": "female"},
    {"id": "record:voice:v4", "sex": "male"},
]


# ------------------------------------------------------------------ 1. Readable Role-First / Human Naming


def test_naming_styles_data_is_open_and_taint_free():
    cfg_path = SEATS_TOOL / "read-data" / "naming-styles.json"
    assert cfg_path.is_file()
    raw_text = cfg_path.read_text(encoding="utf-8")
    assert "xdive" not in raw_text.lower()

    cfg = SEATS_MOD.load_naming_styles()
    assert cfg["default_style"] == "role_first"
    for style in ("role_first", "human_names", "call_signs", "custom_aliases"):
        assert style in cfg["styles"]
    human_names = [
        (h["name"] if isinstance(h, dict) else h) for h in cfg["human_names"]
    ]
    for expected in ("Maya", "Leo", "Sam", "Nora", "Kai", "Tess"):
        assert expected in human_names
    for forbidden in ("Ada", "Theo", "Mina"):
        assert forbidden not in human_names


def test_role_first_derives_crisp_topics_and_falls_back_to_clean_human_names(tmp_path: Path):
    store = tmp_path / "seats.json"
    seats = SEATS_MOD.Seats(store, names=[], voices=VOICES)

    # Crisp 1-word topics from role / working_on / workspace_name
    s_voice = seats.assign("session:t3-voice-1", role="Voice")
    assert s_voice["name"] == "Voice"

    s_git = seats.assign("session:t3-git-1", working_on="Fix git")
    assert s_git["name"] == "Git"

    s_surfaces = seats.assign("session:t3-surf-1", workspace_name="surfaces")
    assert s_surfaces["name"] == "Surfaces"

    s_rust = seats.assign("session:t3-rust-1", working_on="Build rust")
    assert s_rust["name"] == "Rust"

    # Crisp 2-word topic
    s_vg = seats.assign("session:t3-vg-1", role="Voice Gate Fixer")
    assert s_vg["name"] == "Voice Gate"

    # Fallback with NO role/working_on/workspace_name -> clean human name (NOT alien syllables!)
    cfg = SEATS_MOD.load_naming_styles()
    human_pool = {(h["name"] if isinstance(h, dict) else h).casefold() for h in cfg["human_names"]}
    for i in range(10):
        seat = seats.assign(f"session:unnamed-{i:03d}")
        assert seat["name"].casefold() in human_pool, f"Expected human name, got {seat['name']}"


def test_human_names_call_signs_custom_aliases_and_open_custom_style(tmp_path: Path):
    cfg = SEATS_MOD.load_naming_styles()
    human_pool = {(h["name"] if isinstance(h, dict) else h).casefold() for h in cfg["human_names"]}

    # human_names ignores role topic and picks clean human name
    s_human = SEATS_MOD.Seats(tmp_path / "human.json", names=[], voices=VOICES, naming_style="human_names")
    r_h = s_human.assign("session:h-1", role="Voice", working_on="Git")
    assert r_h["name"].casefold() in human_pool

    # call_signs explicitly synthesizes phonetic call-signs
    s_cs = SEATS_MOD.Seats(tmp_path / "cs.json", names=[], voices=VOICES, naming_style="call_signs")
    r_cs = s_cs.assign("session:cs-1", hint="agent session 15bit")
    assert r_cs["name"].isalpha()
    assert r_cs["name"].casefold() not in human_pool

    # custom_aliases honors user alias over role/human
    s_ca = SEATS_MOD.Seats(
        tmp_path / "ca.json",
        names=[],
        voices=VOICES,
        naming_style="custom_aliases",
        custom_aliases={"session:ca-1": "Navigator", "voice": "DJ"},
    )
    assert s_ca.assign("session:ca-1", role="Rust")["name"] == "Navigator"
    assert s_ca.assign("session:ca-2", role="voice")["name"] == "DJ"

    # Open custom DATA style (zero closed enum)
    custom_cfg = json.loads(json.dumps(cfg))
    custom_cfg["styles"]["workspace_only"] = {
        "order": ["role_topic", "human_names"],
        "max_words": 1,
        "max_chars": 16,
    }
    s_open = SEATS_MOD.Seats(
        tmp_path / "open.json",
        names=[],
        voices=VOICES,
        naming_style="workspace_only",
        naming_config=custom_cfg,
    )
    assert s_open.assign("session:open-1", workspace_name="compiler-pipeline")["name"] == "Compiler"


# ------------------------------------------------------------------ 2. Idle Zombie Terminal Filter


def test_activity_truth_data_and_idle_zombie_filter_rust_and_python(tmp_path: Path):
    cfg_path = ACTORS_TOOL / "read-data" / "activity-truth.json"
    assert cfg_path.is_file()
    raw_text = cfg_path.read_text(encoding="utf-8")
    assert "xdive" not in raw_text.lower()
    cfg = ACTORS_MOD.load_activity_truth_config()
    assert float(cfg["working_window_s"]) == 300.0

    procs = [
        # 1. Idle untouched claude sitting in an old terminal (1800s > 300s) -> ZOMBIE!
        ACTORS_MOD.ProcessInfo(
            pid=51001,
            ppid=1,
            stat="S+",
            command="claude --cwd /workspace/old-repo",
            cwd="/workspace/old-repo",
            recent_activity_age_s=1800.0,
        ),
        # 2. Idle codex with NO activity proof -> ZOMBIE!
        ACTORS_MOD.ProcessInfo(
            pid=51002,
            ppid=1,
            stat="S",
            command="codex --cd /workspace/forgotten",
            cwd="/workspace/forgotten",
        ),
        # 3. Recently active claude (age 45s <= 300s) -> ACTIVE STRIP!
        ACTORS_MOD.ProcessInfo(
            pid=51003,
            ppid=1,
            stat="S+",
            command="claude --cwd /workspace/live-repo",
            cwd="/workspace/live-repo",
            recent_activity_age_s=45.0,
        ),
        # 4. Active CPU codex (cpu_pct=15.0) -> ACTIVE STRIP!
        ACTORS_MOD.ProcessInfo(
            pid=51004,
            ppid=1,
            stat="R+",
            command="codex --cd /workspace/busy-repo",
            cwd="/workspace/busy-repo",
            cpu_pct=15.0,
        ),
        # 5. Old claude that IS on_call -> ACTIVE STRIP!
        ACTORS_MOD.ProcessInfo(
            pid=51005,
            ppid=1,
            stat="S",
            command="claude --cwd /workspace/call-repo",
            cwd="/workspace/call-repo",
            recent_activity_age_s=7200.0,
            on_call=True,
        ),
        # 6. Old claude that IS pinned -> ACTIVE STRIP!
        ACTORS_MOD.ProcessInfo(
            pid=51006,
            ppid=1,
            stat="S",
            command="claude --cwd /workspace/pinned-repo",
            cwd="/workspace/pinned-repo",
            recent_activity_age_s=7200.0,
            pinned=True,
        ),
    ]

    reg = ACTORS_MOD.LiveActorRegistry(
        antigravity_roots=[],
        t3_roots=[],
        process_scanner=lambda: list(procs),
        inbox_dir=tmp_path / "inbox",
        signing_key=b"plan2-t3-zombie-filter-test-key!",
        probe_v80_7=False,
    )
    all_actors = reg.refresh()
    by_pid = {a.pid: a for a in all_actors}
    assert len(all_actors) == 6

    # Idle zombies are flagged and excluded from active_strip
    assert by_pid[51001].is_idle_zombie is True and by_pid[51001].active_strip is False
    assert by_pid[51002].is_idle_zombie is True and by_pid[51002].active_strip is False

    # Recently active, CPU active, on_call, and pinned are included in active_strip
    for active_pid in (51003, 51004, 51005, 51006):
        assert by_pid[active_pid].is_idle_zombie is False
        assert by_pid[active_pid].active_strip is True

    strip = reg.active_strip_actors()
    assert {a.pid for a in strip} == {51003, 51004, 51005, 51006}
    assert all(not d["is_idle_zombie"] and d["active_strip"] for d in reg.to_active_strip_dicts())

    # Dynamic pin / unpin rescues and releases an idle zombie cleanly
    reg.pin_actor(by_pid[51001].id)
    assert 51001 in {a.pid for a in reg.active_strip_actors()}
    reg.unpin_actor(by_pid[51001].id)
    assert 51001 not in {a.pid for a in reg.active_strip_actors()}

    # Configurable DATA threshold (`process_working_window_s=30.0` excludes age=45s)
    reg_tight = ACTORS_MOD.LiveActorRegistry(
        antigravity_roots=[],
        t3_roots=[],
        process_scanner=lambda: list(procs),
        inbox_dir=tmp_path / "inbox2",
        signing_key=b"plan2-t3-zombie-filter-test-key!",
        process_working_window_s=30.0,
        probe_v80_7=False,
    )
    reg_tight.refresh()
    assert {a.pid for a in reg_tight.active_strip_actors()} == {51004, 51005, 51006}


# ------------------------------------------------------------------ 3. Open SignalEvent -> OperationSpec[] Triggers


def test_turn_router_open_trigger_bindings_modalities_speaker_gate_and_latency():
    routing_cfg = TURN_ROUTER.load_routing_config()
    assert isinstance(routing_cfg.get("trigger_bindings"), list)
    assert len(routing_cfg["trigger_bindings"]) >= 4
    assert "xdive" not in json.dumps(routing_cfg["trigger_bindings"]).lower()

    actors = [
        {
            "id": "actor-1",
            "name": "Maya",
            "aliases": [],
            "transport": "socket",
            "on_call": True,
            "active": 100.0,
            "status": "working",
            "has_route": True,
        }
    ]

    # 1. Starter DATA voice trigger ("undock") matches immediately even on live_vad
    plan_undock = TURN_ROUTER.route_turn(
        {
            "text": "Undock!",
            "actors": actors,
            "live_vad": True,
            "surface": "agent_chat",
        }
    )
    assert plan_undock["hold_continuation"] is False
    assert len(plan_undock["matched_triggers"]) == 1
    assert plan_undock["matched_triggers"][0]["id"] == "starter:surface-undock"
    assert plan_undock["matched_triggers"][0]["operations"][0]["op"] == "surface_undock"
    assert plan_undock["matched_triggers"][0]["scope"] == "surface"

    # 2. require_speaker_match blocks when speaker_verified=False and fires when True
    plan_locked_denied = TURN_ROUTER.route_turn(
        {"text": "party lock", "actors": actors, "speaker_verified": False}
    )
    assert plan_locked_denied["matched_triggers"] == []

    plan_locked_ok = TURN_ROUTER.route_turn(
        {"text": "party lock", "actors": actors, "speaker_verified": True}
    )
    assert [t["id"] for t in plan_locked_ok["matched_triggers"]] == ["starter:party-lock"]

    # 3. Open modalities + exact / prefix / contains / regex + custom modality ("foot_pedal")
    bindings = [
        {
            "id": "b:silent-prefix",
            "modality": "silent_speech",
            "match_kind": "prefix",
            "pattern": "cafe",
            "operations": [{"op": "profile_overlay_activate", "params": {"overlay": "cafe"}}],
            "scope": "profile",
            "require_speaker_match": False,
        },
        {
            "id": "b:gesture-exact",
            "modality": "gesture",
            "match_kind": "exact",
            "pattern": "two-finger-tap",
            "operations": [{"op": "surface_next"}],
            "scope": "surface",
            "require_speaker_match": False,
        },
        {
            "id": "b:facial-contains",
            "modality": "facial",
            "match_kind": "contains",
            "pattern": "wink_left",
            "operations": [{"op": "confirm_prompt"}],
            "scope": "global",
            "require_speaker_match": False,
        },
        {
            "id": "b:hotkey-regex",
            "modality": "hotkey",
            "match_kind": "regex",
            "pattern": r"^opt\+shift\+[1-9]$",
            "operations": [{"op": "focus_actor_slot"}],
            "scope": "surface",
            "require_speaker_match": False,
        },
        {
            "id": "b:vocal-speaker-gated",
            "modality": "vocal_sound",
            "match_kind": "exact",
            "pattern": "s2-bonk",
            "operations": [{"op": "pause_mic"}],
            "scope": "global",
            "require_speaker_match": True,
            "min_confidence": 0.75,
        },
        {
            "id": "b:open-custom-modality",
            "modality": "foot_pedal",
            "match_kind": "exact",
            "pattern": "double_tap",
            "operations": ["toggle_recording"],
            "scope": "global",
            "require_speaker_match": False,
        },
    ]

    r_silent = TURN_ROUTER.route_turn(
        {"text": "cafe mode please", "signal_modality": "silent_speech", "trigger_bindings": bindings, "actors": actors}
    )
    assert [t["id"] for t in r_silent["matched_triggers"]] == ["b:silent-prefix"]

    r_gest = TURN_ROUTER.route_turn(
        {"text": "two-finger-tap", "signal_modality": "gesture", "trigger_bindings": bindings, "actors": actors}
    )
    assert [t["id"] for t in r_gest["matched_triggers"]] == ["b:gesture-exact"]

    r_face = TURN_ROUTER.route_turn(
        {"text": "pose:wink_left:0.9", "signal_modality": "facial", "trigger_bindings": bindings, "actors": actors}
    )
    assert [t["id"] for t in r_face["matched_triggers"]] == ["b:facial-contains"]

    r_hot = TURN_ROUTER.route_turn(
        {"text": "opt+shift+3", "signal_modality": "hotkey", "trigger_bindings": bindings, "actors": actors}
    )
    assert [t["id"] for t in r_hot["matched_triggers"]] == ["b:hotkey-regex"]

    # Vocal sound gated by BOTH speaker_verified AND min_confidence
    assert (
        TURN_ROUTER.route_turn(
            {
                "text": "s2-bonk",
                "signal_modality": "vocal_sound",
                "speaker_verified": False,
                "signal_confidence": 0.95,
                "trigger_bindings": bindings,
                "actors": actors,
            }
        )["matched_triggers"]
        == []
    )
    assert (
        TURN_ROUTER.route_turn(
            {
                "text": "s2-bonk",
                "signal_modality": "vocal_sound",
                "speaker_verified": True,
                "signal_confidence": 0.50,
                "trigger_bindings": bindings,
                "actors": actors,
            }
        )["matched_triggers"]
        == []
    )
    r_vocal = TURN_ROUTER.route_turn(
        {
            "text": "s2-bonk",
            "signal_modality": "vocal_sound",
            "speaker_verified": True,
            "signal_confidence": 0.92,
            "trigger_bindings": bindings,
            "actors": actors,
        }
    )
    assert [t["id"] for t in r_vocal["matched_triggers"]] == ["b:vocal-speaker-gated"]

    # Arbitrary open modality string (zero closed enum) + string op shorthand
    r_pedal = TURN_ROUTER.route_turn(
        {"text": "double_tap", "signal_modality": "foot_pedal", "trigger_bindings": bindings, "actors": actors}
    )
    assert [t["id"] for t in r_pedal["matched_triggers"]] == ["b:open-custom-modality"]
    assert r_pedal["matched_triggers"][0]["operations"][0]["op"] == "toggle_recording"

    # 4. Existing turn_release coalescing is 100% preserved on normal spoken turns
    r_hold = TURN_ROUTER.route_turn(
        {
            "text": "Please see my um What's on my clipboard?",
            "actors": actors,
            "live_vad": True,
            "surface": "agent_chat",
            "was_joined": True,
        }
    )
    assert r_hold["hold_continuation"] is True
    assert r_hold["reason"] == "hesitation_coalesce_grace"
    assert r_hold["hold_ms"] == 2900
    assert r_hold["matched_triggers"] == []

    # 5. < 0.2 ms Rust matching across 1,000+ custom trigger bindings!
    many_bindings = [
        {
            "id": f"scale:{i:04d}",
            "modality": ("voice_phrase", "gesture", "hotkey", "silent_speech")[i % 4],
            "match_kind": ("exact", "prefix", "contains")[i % 3],
            "pattern": f"scale trigger phrase {i:04d}",
            "operations": [{"op": f"op_{i}"}],
            "scope": "surface",
            "priority": i,
        }
        for i in range(1000)
    ]
    many_bindings.append(
        {
            "id": "scale:target",
            "modality": "voice_phrase",
            "match_kind": "exact",
            "pattern": "launch viewer",
            "operations": [{"op": "surface_viewer_open"}],
            "scope": "surface",
            "priority": 5000,
        }
    )
    req_scale = {
        "text": "launch viewer",
        "actors": actors,
        "trigger_bindings": many_bindings,
        "use_config_triggers": False,
    }
    # Warm once then verify Rust elapsed_us < 200 us (0.2 ms)
    warm = TURN_ROUTER.route_turn(req_scale)
    assert [t["id"] for t in warm["matched_triggers"]] == ["scale:target"]
    samples = [TURN_ROUTER.route_turn(req_scale)["elapsed_us"] for _ in range(15)]
    median_us = sorted(samples)[len(samples) // 2]
    assert median_us < 200, f"Rust trigger matching median {median_us} us exceeded 200 us (0.2 ms) budget"


# ------------------------------------------------------------------ 4. Build-Path Leak Guard


def test_all_three_rust_release_dylibs_have_zero_home_path_leaks():
    home_bytes = str(Path.home()).encode("utf-8")
    dylibs = [
        SEATS_TOOL / "do-work" / "rust" / "target" / "release" / "libseat_assigner.dylib",
        ACTORS_TOOL / "do-work" / "rust" / "target" / "release" / "libactor_discovery.dylib",
        VOICE_TOOL / "do-work" / "rust" / "target" / "release" / "libturn_router.dylib",
    ]
    for path in dylibs:
        assert path.is_file(), f"Missing release dylib: {path}"
        blob = path.read_bytes()
        assert home_bytes not in blob, f"$HOME path leaked into {path}"
