"""Comprehensive tests for L078 pluggable `nuance_scorers`, `proactive_triggers`,
and open DATA `transport-adapters.json` + `register_transport_adapter()`.

Covers:
  - Flipped livestream condition: `obs_live=True` or `camera_gaze="lens"` INSIDE the 45s
    conversation window still scores `monologue_or_camera >= 0.65` -> `stay_quiet` (0 cloud tokens),
    while direct commands and named addresses wake immediately.
  - Warm FTS5 + HotRing persistence on `stay_quiet` / fail-closed / abstain / timeout / crash so
    *"act on what I just said"* and `recall_memory()` retrieve quiet turns immediately.
  - Optional `onnx_speaker_verify` (WeSpeaker-style cosine similarity): reject, abstain band, verify.
  - Optional `http_or_local_classifier` supporting Valen 3-prob, `saa-sdk`, `Lucy-BERT`, plus live
    local HTTP endpoint forwarding `obs_live` & `camera_gaze` features.
  - Fail-closed guarantees: timeout (async & sync), crash, and `abstain_band` -> `stay_quiet`
    stamping `NuanceDecision.metadata` with `{scorer_id, model_ref, confidence, latency_ms, provenance}`.
  - Proactive triggers: worker events (`needs_input`, `failed`, `completed`, cooldown, livestream defer)
    and `screen_delta` + `voice` co-occurrence.
  - Custom runtime scorer & DATA-only threshold/scorer configuration without code changes.
  - Open DATA `transport-adapters.json` + `register_transport_adapter()` replacing closed 4-string checks
    in `session.py`.
"""

from __future__ import annotations

import asyncio
import copy
import http.server
import json
import threading
import time
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from xdive.config import Config
from xdive.server import session as session_mod
from xdive.server.session import (
    LiveStartError,
    Session,
    get_transport_adapter,
    is_valid_voice_transport_mode,
    list_transport_adapters,
    register_transport_adapter,
    unregister_transport_adapter,
)

from voice_turn.server.live_desk import (
    LiveDesk,
    ScorerInput,
    ScorerResult,
    load_live_desk_config,
    register_nuance_scorer,
    unregister_nuance_scorer,
)
from voice_turn.server.memory_store import MemoryStore


REQUIRED_META_KEYS = {"scorer_id", "model_ref", "confidence", "latency_ms", "provenance"}


def _assert_stamped_metadata(decision) -> None:
    assert isinstance(decision.metadata, dict)
    assert REQUIRED_META_KEYS.issubset(decision.metadata.keys())
    assert isinstance(decision.metadata["scorer_id"], str) and decision.metadata["scorer_id"]
    assert isinstance(decision.metadata["model_ref"], str)
    assert isinstance(decision.metadata["confidence"], (int, float))
    assert isinstance(decision.metadata["latency_ms"], (int, float)) and decision.metadata["latency_ms"] >= 0.0
    assert isinstance(decision.metadata["provenance"], str) and decision.metadata["provenance"]


# ---------------------------------------------------------------------------
# 1. DATA files declare open scorers, proactive triggers & transport adapters
# ---------------------------------------------------------------------------


def test_data_files_declare_scorers_proactive_triggers_and_open_transports():
    desk_cfg = load_live_desk_config()
    assert "nuance_scorers" in desk_cfg
    chain = desk_cfg["nuance_scorers"]["chain"]
    ids = [entry["id"] for entry in chain]
    assert "rules_fastpath" in ids
    assert "onnx_speaker_verify" in ids
    assert "http_or_local_classifier" in ids

    pt = desk_cfg["proactive_triggers"]
    assert {"needs_input", "failed", "completed"}.issubset(pt["worker_events"].keys())
    assert "screen_delta_voice_cooccurrence" in pt

    adapters = list_transport_adapters()
    for expected in (
        "cascaded_duplex",
        "realtime_native",
        "turn_based",
        "duplex_cascade",
        "amphion_live",
        "gander",
        "gpt_live",
        "gemini_live_duplex",
    ):
        assert expected in adapters, f"missing DATA transport adapter {expected!r}"


# ---------------------------------------------------------------------------
# 2. Flipped Condition: Livestream / Camera-Lens Monologue INSIDE 45s Window
# ---------------------------------------------------------------------------


def test_livestream_obs_live_and_camera_gaze_monologue_stay_quiet_inside_45s_window_and_recall(tmp_path):
    """Inside the 45s conversation window, `obs_live=True` or `camera_gaze='lens'` monologue
    scores `monologue_or_camera >= 0.65` -> `stay_quiet` (0 cloud tokens, persisted to HotRing +
    Warm FTS5), while direct commands and named addresses wake immediately."""
    clock = [100_000]
    store = MemoryStore(tmp_path, clock_ms=lambda: clock[0])
    desk = LiveDesk(
        clock_ms=lambda: clock[0],
        quiet_by_default_while_unaddressed=True,
        conversation_window_ms=45_000,
        memory_store=store,
    )
    try:
        # Turn 1: Named command opens the 45s monotonic conversation window
        d1 = desk.evaluate("Neon check the release build", known_actors=["Neon"])
        assert d1.effect == "act_now" and d1.should_wake is True
        assert d1.conversation_active is True
        _assert_stamped_metadata(d1)

        # Advance 5s (well inside 45s conversation window!)
        clock[0] += 5_000
        assert desk.conversation_active()[0] is True

        # Turn 2a: obs_live=True monologue inside 45s window -> stay_quiet (0 cloud tokens!)
        d2 = desk.evaluate(
            "So as you can see here the quantum tangerine banner looks great today.",
            known_actors=["Neon"],
            obs_live=True,
        )
        assert d2.effect == "stay_quiet" and d2.should_wake is False
        assert d2.metadata["probs"]["monologue_or_camera"] >= 0.65
        assert d2.metadata["latency_ms"] < 15.0  # <2ms typical fastpath
        _assert_stamped_metadata(d2)

        # Turn 2b: camera_gaze="lens" (even with obs_live=False) inside 45s window -> stay_quiet!
        clock[0] += 2_000
        d3 = desk.evaluate(
            "Honestly I really enjoy how smooth this timeline feels when streaming.",
            known_actors=["Neon"],
            obs_live=False,
            camera_gaze="lens",
        )
        assert d3.effect == "stay_quiet" and d3.should_wake is False
        assert d3.metadata["probs"]["monologue_or_camera"] >= 0.65
        assert "camera_gaze_lens" in d3.reason
        _assert_stamped_metadata(d3)

        # Both quiet monologues MUST be saved in HotRing AND Warm FTS5!
        ring_texts = [ev.text for ev in desk.ring.recent_events()]
        assert any("quantum tangerine banner" in t for t in ring_texts)
        assert any("timeline feels when streaming" in t for t in ring_texts)

        recalled_warm = store.recall_memory("quantum tangerine banner")
        assert recalled_warm["count"] >= 1
        assert any("quantum tangerine banner" in h["text"] for h in recalled_warm["hits"])

        # Turn 3: Direct recall command inside 45s window while obs_live=True wakes immediately
        # and attaches the quiet monologue in hot_context!
        clock[0] += 2_000
        d4 = desk.evaluate(
            "act on what I just said",
            known_actors=["Neon"],
            obs_live=True,
            camera_gaze="lens",
        )
        assert d4.effect == "act_now" and d4.should_wake is True
        assert d4.references_prior_context is True
        assert d4.hot_context is not None
        assert "quantum tangerine banner" in d4.hot_context["summary"]
        _assert_stamped_metadata(d4)

        # Turn 4: Direct imperative command while obs_live=True wakes immediately
        clock[0] += 2_000
        d5 = desk.evaluate("open the release notes", known_actors=["Neon"], obs_live=True)
        assert d5.effect == "act_now" and d5.should_wake is True
        assert d5.reason == "direct_command_in_livestream"
        _assert_stamped_metadata(d5)

        # Turn 5: Named actor while obs_live=True + camera_gaze="lens" wakes immediately
        clock[0] += 2_000
        d6 = desk.evaluate("Neon run the pytest suite", known_actors=["Neon"], obs_live=True, camera_gaze="lens")
        assert d6.effect == "act_now" and d6.should_wake is True
        assert d6.addressed_actor == "Neon"
        _assert_stamped_metadata(d6)
    finally:
        store.close()


# ---------------------------------------------------------------------------
# 3. Speaker-ID Verification (`onnx_speaker_verify` / WeSpeaker-style)
# ---------------------------------------------------------------------------


def test_onnx_speaker_verify_rejects_impostor_abstains_uncertain_and_allows_enrolled(tmp_path):
    base = copy.deepcopy(load_live_desk_config())
    for entry in base["nuance_scorers"]["chain"]:
        if entry["id"] == "onnx_speaker_verify":
            entry["enabled"] = True

    store = MemoryStore(tmp_path)
    desk = LiveDesk(config=base, memory_store=store)
    enrolled = [1.0, 0.0, 0.0, 0.0]

    try:
        # Impostor speaker (cosine similarity ~0.10 < 0.58) saying named command -> REJECTED!
        d_reject = desk.evaluate(
            "Neon delete the production database",
            known_actors=["Neon"],
            speaker_embedding=[0.1, 0.99, 0.0, 0.0],
            enrolled_embedding=enrolled,
        )
        assert d_reject.effect == "stay_quiet" and d_reject.should_wake is False
        assert d_reject.reason == "speaker_id_rejected"
        assert d_reject.metadata["scorer_id"] == "onnx_speaker_verify"
        assert "wespeaker" in d_reject.metadata["model_ref"].lower()
        assert d_reject.metadata["provenance"] == "onnx_speaker_verify:rejected"
        _assert_stamped_metadata(d_reject)
        # Still persisted to HotRing + Warm FTS5!
        assert store.recall_memory("delete the production database")["count"] >= 1

        # Uncertain speaker similarity inside abstain_band [0.58, 0.72] -> FAIL-CLOSED stay_quiet!
        d_abstain = desk.evaluate(
            "Neon restart staging",
            known_actors=["Neon"],
            speaker_similarity=0.65,
        )
        assert d_abstain.effect == "stay_quiet" and d_abstain.should_wake is False
        assert d_abstain.metadata["provenance"] == "fail_closed:abstain_band"
        _assert_stamped_metadata(d_abstain)

        # Enrolled owner (cosine similarity ~0.99 >= 0.72) -> VERIFIED -> WAKES!
        d_ok = desk.evaluate(
            "Neon run the unit tests",
            known_actors=["Neon"],
            speaker_embedding=[0.99, 0.1, 0.0, 0.0],
            enrolled_embedding=enrolled,
        )
        assert d_ok.effect == "act_now" and d_ok.should_wake is True
        assert d_ok.addressed_actor == "Neon"
        _assert_stamped_metadata(d_ok)
    finally:
        store.close()


# ---------------------------------------------------------------------------
# 4. Pluggable `http_or_local_classifier` (Valen 3-prob, saa-sdk, Lucy-BERT, HTTP)
# ---------------------------------------------------------------------------


def test_http_or_local_classifier_valen_saa_sdk_lucy_bert_and_abstain_band(tmp_path):
    base = copy.deepcopy(load_live_desk_config())
    for entry in base["nuance_scorers"]["chain"]:
        if entry["id"] == "http_or_local_classifier":
            entry["enabled"] = True

    store = MemoryStore(tmp_path)
    desk = LiveDesk(config=base, memory_store=store)
    desk.touch_conversation("Neon")  # open 45s window so classifier runs on follow-ups

    try:
        # 4a. Valen 3-prob: high monologue -> stay_quiet
        d_valen_mono = desk.evaluate(
            "yeah that part was super interesting",
            features={
                "classifier_response": {
                    "model_ref": "valen:3prob-v1",
                    "probs": {"addressed": 0.12, "monologue_or_camera": 0.81, "background": 0.07},
                }
            },
        )
        assert d_valen_mono.effect == "stay_quiet" and d_valen_mono.should_wake is False
        assert d_valen_mono.metadata["model_ref"] == "valen:3prob-v1"
        assert d_valen_mono.metadata["confidence"] == pytest.approx(0.81, abs=1e-4)
        _assert_stamped_metadata(d_valen_mono)

        # 4b. Valen 3-prob: uncertain score inside abstain_band [0.35, 0.65] -> fail-closed stay_quiet + Warm FTS5
        d_abstain = desk.evaluate(
            "maybe we should ship the purple flamingo banner",
            features={
                "classifier_response": {
                    "model_ref": "valen:3prob-v1",
                    "probs": {"addressed": 0.50, "monologue_or_camera": 0.44, "background": 0.06},
                }
            },
        )
        assert d_abstain.effect == "stay_quiet" and d_abstain.should_wake is False
        assert d_abstain.metadata["provenance"] == "fail_closed:abstain_band"
        assert d_abstain.reason == "abstain_band"
        _assert_stamped_metadata(d_abstain)
        assert store.recall_memory("purple flamingo banner")["count"] >= 1

        # 4c. saa-sdk binary device_directed_prob: uncertain -> fail-closed; high -> wake
        d_saa_abstain = desk.evaluate(
            "check that out",
            features={"classifier_response": {"model_ref": "saa-sdk:v2", "device_directed_prob": 0.52}},
        )
        assert (
            d_saa_abstain.effect == "stay_quiet" and d_saa_abstain.metadata["provenance"] == "fail_closed:abstain_band"
        )

        d_saa_wake = desk.evaluate(
            "deploy the canary build now",
            features={"classifier_response": {"model_ref": "saa-sdk:v2", "device_directed_prob": 0.88}},
        )
        assert d_saa_wake.effect == "act_now" and d_saa_wake.should_wake is True
        assert d_saa_wake.metadata["model_ref"] == "saa-sdk:v2"

        # 4d. Lucy-BERT label+score format: monologue suppresses; addressed wakes
        d_lucy_mono = desk.evaluate(
            "okay moving on to the next slide",
            features={
                "classifier_response": [
                    {"label": "monologue", "score": 0.89},
                    {"label": "addressed", "score": 0.11},
                ]
            },
        )
        assert d_lucy_mono.effect == "stay_quiet" and d_lucy_mono.should_wake is False

        d_lucy_wake = desk.evaluate(
            "summarize the diff",
            features={"classifier_response": {"label": "addressed", "score": 0.91, "model_ref": "lucy-bert:base"}},
        )
        assert d_lucy_wake.effect == "act_now" and d_lucy_wake.should_wake is True
        assert d_lucy_wake.metadata["model_ref"] == "lucy-bert:base"
    finally:
        store.close()


def test_http_classifier_endpoint_receives_obs_live_and_camera_gaze_features():
    """Live local HTTP endpoint receives DATA-selected features including `obs_live` and `camera_gaze`."""
    received_payloads: list[dict] = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            body = json.loads(self.rfile.read(length).decode("utf-8"))
            received_payloads.append(body)
            resp = json.dumps(
                {
                    "model_ref": "http:valen-local",
                    "probs": {"addressed": 0.86, "monologue_or_camera": 0.10, "background": 0.04},
                }
            ).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(resp)))
            self.end_headers()
            self.wfile.write(resp)

        def log_message(self, *_args):
            return

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()

    try:
        cfg = copy.deepcopy(load_live_desk_config())
        for entry in cfg["nuance_scorers"]["chain"]:
            if entry["id"] == "http_or_local_classifier":
                entry["enabled"] = True
                entry["endpoint_url"] = f"http://127.0.0.1:{port}/score"
                entry["timeout_ms"] = 500
                entry["always_run"] = True

        desk = LiveDesk(config=cfg)
        decision = asyncio.run(
            desk.evaluate_async(
                "Neon open the dashboard",
                known_actors=["Neon"],
                obs_live=False,
                camera_gaze="screen",
            )
        )
        assert decision.effect == "act_now" and decision.should_wake is True
        assert decision.metadata["model_ref"] == "http:valen-local"
        assert len(received_payloads) == 1
        sent_feats = received_payloads[0]["features"]
        assert sent_feats["obs_live"] is False
        assert sent_feats["camera_gaze"] == "screen"
        assert sent_feats["text"] == "Neon open the dashboard"
    finally:
        server.shutdown()
        server.server_close()


# ---------------------------------------------------------------------------
# 5. Timeout Fail-Closed & Crash Fail-Closed (Async & Sync) + Warm FTS5 Recall
# ---------------------------------------------------------------------------


def test_timeout_and_crash_fail_closed_preserving_hot_ring_and_warm_fts5(tmp_path):
    store = MemoryStore(tmp_path)
    desk = LiveDesk(memory_store=store)

    async def slow_async_scorer(_inp: ScorerInput):
        await asyncio.sleep(0.25)
        return {"verdict": "wake", "confidence": 0.99}

    def slow_sync_scorer(_inp: ScorerInput):
        time.sleep(0.20)
        return {"verdict": "wake", "confidence": 0.99}

    def crashing_scorer(_inp: ScorerInput):
        raise RuntimeError("synthetic onnx runtime fault")

    try:
        # 5a. Async timeout -> fail-closed stay_quiet + saved in HotRing + Warm FTS5
        desk.register_nuance_scorer(
            "slow_async",
            slow_async_scorer,
            spec={"model_ref": "test:slow-async", "timeout_ms": 25, "enforce_timeout": True},
        )
        d_to_async = asyncio.run(desk.evaluate_async("Neon remember the cobalt otter token", known_actors=["Neon"]))
        assert d_to_async.effect == "stay_quiet" and d_to_async.should_wake is False
        assert d_to_async.metadata["scorer_id"] == "slow_async"
        assert d_to_async.metadata["model_ref"] == "test:slow-async"
        assert d_to_async.metadata["confidence"] == 0.0
        assert d_to_async.metadata["provenance"] == "fail_closed:timeout"
        _assert_stamped_metadata(d_to_async)
        assert any("cobalt otter token" in ev.text for ev in desk.ring.recent_events())
        assert store.recall_memory("cobalt otter token")["count"] >= 1
        desk.unregister_nuance_scorer("slow_async")

        # 5b. Sync timeout -> fail-closed stay_quiet + saved in HotRing + Warm FTS5
        desk.register_nuance_scorer(
            "slow_sync",
            slow_sync_scorer,
            spec={"model_ref": "test:slow-sync", "timeout_ms": 25, "enforce_timeout": True},
        )
        d_to_sync = desk.evaluate("Neon remember the emerald falcon token", known_actors=["Neon"])
        assert d_to_sync.effect == "stay_quiet" and d_to_sync.should_wake is False
        assert d_to_sync.metadata["provenance"] == "fail_closed:timeout"
        _assert_stamped_metadata(d_to_sync)
        assert store.recall_memory("emerald falcon token")["count"] >= 1
        desk.unregister_nuance_scorer("slow_sync")

        # 5c. Scorer crash -> fail-closed stay_quiet + saved in HotRing + Warm FTS5
        desk.register_nuance_scorer(
            "crash_test",
            crashing_scorer,
            spec={"model_ref": "test:crasher", "timeout_ms": 50},
        )
        d_crash = asyncio.run(desk.evaluate_async("Neon remember the crimson alpaca token", known_actors=["Neon"]))
        assert d_crash.effect == "stay_quiet" and d_crash.should_wake is False
        assert d_crash.metadata["scorer_id"] == "crash_test"
        assert d_crash.metadata["provenance"] == "fail_closed:error"
        assert d_crash.metadata["confidence"] == 0.0
        assert "RuntimeError" in d_crash.metadata.get("error", "")
        _assert_stamped_metadata(d_crash)
        assert store.recall_memory("crimson alpaca token")["count"] >= 1
        desk.unregister_nuance_scorer("crash_test")
    finally:
        store.close()


# ---------------------------------------------------------------------------
# 6. Custom Runtime Scorer & DATA-Only Threshold Override (Zero Code Changes)
# ---------------------------------------------------------------------------


def test_custom_runtime_scorer_and_data_file_override_without_code_changes(tmp_path):
    """Registering a scorer at runtime OR overriding thresholds in a custom DATA JSON
    takes effect immediately with zero Python edits."""
    seen_inputs: list[ScorerInput] = []

    def custom_domain_scorer(inp: ScorerInput) -> ScorerResult:
        seen_inputs.append(inp)
        if "secret wake phrase" in inp.text.lower():
            return ScorerResult(
                scorer_id="custom_domain_gate",
                model_ref="runtime:domain-v1",
                probs={"addressed": 0.93, "monologue_or_camera": 0.07},
                confidence=0.93,
                reason="custom_domain_wake",
                provenance="custom_scorer:domain-v1",
            )
        return ScorerResult(
            scorer_id="custom_domain_gate",
            model_ref="runtime:domain-v1",
            verdict="pass",
            confidence=1.0,
        )

    register_nuance_scorer(
        "custom_domain_gate",
        custom_domain_scorer,
        spec={"order": 50, "timeout_ms": 50, "always_run": True},
    )
    try:
        # Write a custom DATA JSON raising wake_threshold to 0.95 to prove DATA controls thresholds
        custom_cfg = copy.deepcopy(load_live_desk_config())
        custom_cfg["nuance_scorers"]["default_wake_threshold"] = 0.95
        custom_cfg["nuance_scorers"]["default_abstain_band"] = [0.35, 0.95]
        cfg_file = tmp_path / "custom-live-desk.json"
        cfg_file.write_text(json.dumps(custom_cfg), encoding="utf-8")

        desk_strict = LiveDesk(config_path=cfg_file, quiet_by_default_while_unaddressed=True)
        # 0.93 is inside strict DATA abstain_band [0.35, 0.95] -> fail-closed!
        d_strict = desk_strict.evaluate("this has the secret wake phrase")
        assert d_strict.effect == "stay_quiet" and d_strict.metadata["provenance"] == "fail_closed:abstain_band"

        # With default DATA (wake_threshold=0.65), 0.93 wakes immediately!
        desk_default = LiveDesk(quiet_by_default_while_unaddressed=True)
        d_wake = desk_default.evaluate("this has the secret wake phrase")
        assert d_wake.effect == "act_now" and d_wake.should_wake is True
        assert d_wake.metadata["scorer_id"] == "custom_domain_gate"
        assert d_wake.metadata["model_ref"] == "runtime:domain-v1"
        assert len(seen_inputs) == 2
    finally:
        unregister_nuance_scorer("custom_domain_gate")


# ---------------------------------------------------------------------------
# 7. Proactive Triggers: Worker Events + Screen-Delta & Voice Co-Occurrence
# ---------------------------------------------------------------------------


def test_proactive_triggers_worker_events_and_screen_delta_voice_cooccurrence(tmp_path):
    clock = [50_000]
    store = MemoryStore(tmp_path, clock_ms=lambda: clock[0])
    desk = LiveDesk(
        clock_ms=lambda: clock[0],
        quiet_by_default_while_unaddressed=True,
        memory_store=store,
    )
    try:
        # 7a. Worker needs_input wakes proactively
        d_ni = desk.evaluate_proactive_trigger("needs_input", "Which deploy target should I pick?", actor="Carbon")
        assert d_ni.effect == "act_now" and d_ni.should_wake is True
        assert d_ni.reason == "proactive_worker:needs_input"
        _assert_stamped_metadata(d_ni)

        # 7b. Cooldown suppresses immediate duplicate within 5000ms
        clock[0] += 1_000
        d_cd = desk.evaluate_proactive_trigger("needs_input", "Still waiting...", actor="Carbon")
        assert d_cd.effect == "stay_quiet" and d_cd.should_wake is False
        assert "cooldown" in d_cd.reason

        # 7c. After cooldown, failed & completed wake cleanly
        clock[0] += 6_000
        d_fail = desk.evaluate_proactive_trigger("failed", "Build exited with code 1", actor="Carbon")
        assert d_fail.effect == "act_now" and d_fail.should_wake is True
        d_done = desk.evaluate(
            "Migration finished cleanly",
            modality="worker_event",
            actor="Neon",
            features={"worker_event": "completed"},
        )
        assert d_done.effect == "act_now" and d_done.should_wake is True

        # 7d. While obs_live=True and interrupt_monologue=False, worker event defers quietly (saved to Warm FTS5)
        clock[0] += 12_000
        d_defer = desk.evaluate_proactive_trigger(
            "completed",
            "Nightly benchmark summary ready",
            actor="Neon",
            obs_live=True,
        )
        assert d_defer.effect == "stay_quiet" and d_defer.should_wake is False
        assert "deferred_livestream" in d_defer.reason
        assert store.recall_memory("Nightly benchmark summary ready")["count"] >= 1

        # 7e. Screen-delta + deictic voice co-occurrence wakes outside conversation window
        desk.close_conversation()
        clock[0] += 20_000
        desk.observe("screen", "screen_delta", "App: Cursor | Window: TypeError in live_desk.py")
        clock[0] += 2_000
        d_co = desk.evaluate("what is this error on my screen", modality="voice", quiet_by_default=True)
        assert d_co.effect == "act_now" and d_co.should_wake is True
        assert d_co.reason == "proactive:screen_delta_voice_cooccurrence"
        assert d_co.hot_context is not None and "TypeError in live_desk.py" in d_co.hot_context["summary"]
        _assert_stamped_metadata(d_co)

        # 7f. Same co-occurrence while obs_live=True stays quiet (flipped livestream rule wins!)
        desk.close_conversation()
        clock[0] += 2_000
        desk.observe("screen", "screen_delta", "App: OBS | Window: Stream Preview")
        clock[0] += 1_000
        d_co_live = desk.evaluate(
            "look at this neat layout on my screen",
            modality="voice",
            quiet_by_default=True,
            obs_live=True,
        )
        assert d_co_live.effect == "stay_quiet" and d_co_live.should_wake is False
    finally:
        store.close()


# ---------------------------------------------------------------------------
# 8. Open DATA `transport-adapters.json` + `register_transport_adapter()` in Session
# ---------------------------------------------------------------------------


def test_session_accepts_open_data_transport_adapters_and_rejects_unknown(tmp_path):
    """`session.create`, `resolved_voice_transport_mode`, and `live_start` use open DATA
    `transport-adapters.json` instead of closed 4-string checks."""

    async def run():
        cfg = Config(data_dir=str(tmp_path), stt="parakeet:v3", live_silence_ms=200)
        s = Session(cfg)
        s.emit = AsyncMock()
        s.ws = SimpleNamespace(send=AsyncMock())
        try:
            # Open DATA adapters beyond the old 4 strings are accepted in session.create!
            for mode in ("duplex_cascade", "amphion_live", "gander", "gpt_live", "gemini_live_duplex"):
                await s.create({"voice_transport_mode": mode})
                assert s.voice_transport_mode == mode
                assert s.resolved_voice_transport_mode() == mode

            # Unknown transport mode is still refused cleanly in both session.create and live_start
            assert is_valid_voice_transport_mode("totally_unknown_transport_999") is False
            with pytest.raises(ValueError, match="voice_transport_mode"):
                await s.create({"voice_transport_mode": "totally_unknown_transport_999"})
            with pytest.raises(ValueError, match="voice_transport_mode"):
                await s.live_start(transport_mode="totally_unknown_transport_999")

            # DATA adapter `duplex_cascade` starts cleanly via cascaded_duplex kind
            await s.live_start(transport_mode="duplex_cascade")
            assert s.live_active is True
            assert s.live_transport_mode == "duplex_cascade"
            live_on = [c for c in s.emit.await_args_list if c.args == ("live.state",)][-1]
            assert live_on.kwargs["on"] is True
            assert live_on.kwargs["transport"] == "duplex_cascade"
            assert live_on.kwargs["provider"] == "duplex_cascade:parakeet:v3"
            await s.live_stop()
            assert s.live_active is False

            # DATA adapter `amphion_live` (external_duplex with cascaded_duplex fallback) starts cleanly
            await s.live_start(transport_mode="amphion_live")
            assert s.live_active is True
            assert s.live_transport_mode == "amphion_live"
            await s.live_stop()
            assert s.live_active is False
        finally:
            await s.close()

    asyncio.run(run())


def test_register_transport_adapter_at_runtime_without_code_changes(tmp_path):
    """Registering a brand-new transport adapter at runtime works across `session.create`,
    `resolved_voice_transport_mode()`, `live_start()`, and `live_stop()` without touching Python code."""
    lifecycle: list[tuple[str, str]] = []

    async def custom_starter(_session, *, provider=None, speak=False, descriptor=None):
        lifecycle.append(("start", str((descriptor or {}).get("id"))))

    async def custom_stopper(_session, *, notify=True, disconnected=False, descriptor=None):
        lifecycle.append(("stop", str((descriptor or {}).get("id"))))

    register_transport_adapter(
        "neural_duplex_v9",
        {
            "kind": "custom_runtime",
            "allows_live_start": True,
            "duplex": True,
            "local_voice": True,
            "provider_label": "neural_duplex_v9:local",
            "audio_rate": 24000,
            "fps": 2.0,
        },
        starter=custom_starter,
        stopper=custom_stopper,
    )

    try:
        assert get_transport_adapter("neural_duplex_v9") is not None
        assert is_valid_voice_transport_mode("neural_duplex_v9") is True

        async def run():
            s = Session(Config(data_dir=str(tmp_path)))
            s.emit = AsyncMock()
            s.ws = SimpleNamespace(send=AsyncMock())
            try:
                await s.create({"voice_transport_mode": "neural_duplex_v9"})
                assert s.resolved_voice_transport_mode() == "neural_duplex_v9"

                await s.live_start()
                assert s.live_active is True
                assert s.live_transport_mode == "neural_duplex_v9"
                live_on = [c for c in s.emit.await_args_list if c.args == ("live.state",)][-1]
                assert live_on.kwargs["on"] is True
                assert live_on.kwargs["transport"] == "neural_duplex_v9"
                assert live_on.kwargs["provider"] == "neural_duplex_v9:local"
                assert live_on.kwargs["fps"] == 2.0

                await s.live_stop()
                assert s.live_active is False
                assert s.live_transport_mode is None
                live_off = [c for c in s.emit.await_args_list if c.args == ("live.state",)][-1]
                assert live_off.kwargs["on"] is False
                assert live_off.kwargs["transport"] == "neural_duplex_v9"
            finally:
                await s.close()

        asyncio.run(run())
        assert lifecycle == [("start", "neural_duplex_v9"), ("stop", "neural_duplex_v9")]
    finally:
        unregister_transport_adapter("neural_duplex_v9")
        assert get_transport_adapter("neural_duplex_v9") is None


def test_data_only_transport_adapters_file_override_without_code_changes(tmp_path, monkeypatch):
    """Adding a new transport adapter only in a DATA JSON override works with zero Python edits."""
    custom_data = copy.deepcopy(session_mod.load_transport_adapters_config())
    custom_data["adapters"]["refused_custom_mode"] = {
        "id": "refused_custom_mode",
        "kind": "turn_based",
        "allows_live_start": False,
        "refusal_error": "custom data mode refuses live start",
        "enabled": True,
    }
    override_path = tmp_path / "transport-adapters.json"
    override_path.write_text(json.dumps(custom_data), encoding="utf-8")
    monkeypatch.setenv("XDIVE_TRANSPORT_ADAPTERS_CONFIG", str(override_path))

    assert is_valid_voice_transport_mode("refused_custom_mode") is True

    async def run():
        s = Session(Config(data_dir=str(tmp_path)))
        s.emit = AsyncMock()
        try:
            with pytest.raises(LiveStartError, match="custom data mode refuses live start"):
                await s.live_start(transport_mode="refused_custom_mode")
        finally:
            await s.close()

    asyncio.run(run())


def test_session_livestream_state_persists_quiet_monologue_to_warm_fts5(tmp_path):
    """End-to-end Session wires `client.state` (`obs_live`, `camera_gaze`) and `memory_store`
    into `self.live_desk` so quiet monologues are recallable via `s.recall_memory()`."""

    async def run():
        s = Session(Config(data_dir=str(tmp_path)))
        s.emit = AsyncMock()
        s.ws = SimpleNamespace(send=AsyncMock())
        try:
            await s.receive(
                json.dumps(
                    {
                        "type": "client.state",
                        "data": {"obs_live": True, "camera_gaze": "lens"},
                    }
                )
            )
            s.live_desk.touch_conversation("Neon")
            decision, _ = await s.live_desk.handle_event_async(
                "Hey stream, the sapphire penguin deploy script is super clean.",
                modality="voice",
                actor="person",
                source="live",
                known_actors=["Neon"],
                obs_live=bool(s.state.get("obs_live", False)),
                camera_gaze=s.state.get("camera_gaze"),
            )
            assert decision.effect == "stay_quiet" and decision.should_wake is False
            _assert_stamped_metadata(decision)

            recalled = s.recall_memory("sapphire penguin deploy script")
            assert recalled["count"] >= 1
            assert any("sapphire penguin" in h["text"] for h in recalled["hits"])
        finally:
            await s.close()

    asyncio.run(run())
