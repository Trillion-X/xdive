"""The voice gate's Freefall side on made-up voices. The verdict is the copied know-who-is-in-this tool's judge_me (its own
tests live in the tool); these tests check the glue: the print marked me is required, a line is judged by the tool and
logged with its ms, and the gate is off, logged once, when the voice model or the print marked me is missing."""

import asyncio
import json
import random
import tempfile
import unittest
from pathlib import Path

from xdive.audio import voice_gate

TOOL = voice_gate.TOOL
who_is_in = voice_gate._load(TOOL / "read-data" / "who_is_in.py", "voice_gate_test_who_is_in")

AXIS = {"me": 0, "other": 1}
RNG = random.Random(7)


def sample(axis, size=256, noise=0.03):
    """One measurement of a made-up voice: its axis plus noise."""
    vector = [RNG.uniform(-noise, noise) for _ in range(size)]
    vector[AXIS[axis]] += 1.0
    return who_is_in.unit(vector)


def print_of(name, axis, me=False):
    return {"person": name, "name": name.title(), "me": me, "samples": [sample(axis), sample(axis)]}


def prints():
    return [print_of("enrolled-me", "me", me=True), print_of("enrolled-other", "other")]


def judged(vector, ms):
    """Runs gate.judge on a finished measurement of (vector, ms) and returns (verdict, log lines)."""
    lines = []
    gate = voice_gate.VoiceGate(lines.append)
    gate._ready = (who_is_in, None, prints())

    async def run():
        done = asyncio.get_running_loop().create_future()
        done.set_result((vector, ms))
        return await gate.judge(done)

    return asyncio.run(run()), lines


class Judging(unittest.TestCase):
    def test_the_enrolled_me_line_is_me_and_logged_with_its_ms(self):
        verdict, lines = judged(sample("me"), 31.4)
        self.assertEqual(verdict, "me")
        self.assertEqual(lines, ["voice gate: me in 31 ms"])

    def test_another_enrolled_voice_is_other(self):
        self.assertEqual(judged(sample("other"), 30.0)[0], "other")

    def test_a_line_too_short_to_measure_is_short(self):
        self.assertEqual(judged(None, 2.0)[0], "short")

    def test_the_gate_judges_with_the_copied_tool(self):
        self.assertEqual(voice_gate.TOOL, TOOL)
        self.assertTrue(hasattr(who_is_in, "judge_me"))


class Off(unittest.TestCase):
    def test_without_the_print_marked_me_the_gate_is_off_and_says_why_once(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "voice-print.json"
            path.write_text(json.dumps({"enrolled-other": print_of("enrolled-other", "other")}), encoding="utf-8")
            saved = voice_gate.PRINTS
            voice_gate.PRINTS = path
            try:
                lines = []
                gate = voice_gate.VoiceGate(lines.append)
                self.assertIsNone(gate.start(b"\x00\x00" * 2400))
                self.assertIsNone(gate.start(b"\x00\x00" * 2400))
            finally:
                voice_gate.PRINTS = saved
        self.assertEqual(len(lines), 1)
        self.assertIn("exactly one voice print must be marked me", lines[0])


class ShortLines(unittest.TestCase):
    """A line too short to judge goes on only when it is a stop or pause phrase from the hearing rows."""

    def test_a_short_stop_phrase_goes_on(self):
        from xdive.audio.utterance import is_stop

        self.assertTrue(is_stop("stop"))
        self.assertTrue(voice_gate.lets_through(*judged_short("stop", is_stop)))

    def test_a_short_pause_phrase_goes_on(self):
        from xdive.server.mic import Mic

        self.assertTrue(voice_gate.lets_through(*judged_short("pause", lambda t: Mic().heard_pause(t))))

    def test_a_short_line_that_is_not_a_phrase_is_dropped(self):
        from xdive.audio.utterance import is_stop

        self.assertFalse(voice_gate.lets_through(*judged_short("mm", is_stop)))

    def test_a_stop_word_from_another_voice_is_dropped(self):
        self.assertFalse(voice_gate.lets_through("other", True))
        self.assertFalse(voice_gate.lets_through("unsure", True))
        self.assertTrue(voice_gate.lets_through("me", False))


def judged_short(text, phrase_test):
    """The verdict for a line too short to measure (no vector) and whether its words are a stop or pause phrase."""
    return judged(None, 2.0)[0], phrase_test(text)


def _pcm_tone(
    seconds: float, *, rate: int = 24000, freq_hz: float = 240.0, amp: float = 0.25, dc: float = 0.0
) -> bytes:
    import math
    import numpy as np

    n = int(seconds * rate)
    t = np.arange(n, dtype=np.float32) / float(rate)
    sig = amp * np.sin(2.0 * math.pi * freq_hz * t) + 0.4 * amp * np.sin(2.0 * math.pi * (freq_hz * 2.0) * t) + dc
    sig = np.clip(sig, -1.0, 1.0)
    return (sig * 32767.0).astype("<i2").tobytes()


class MicAgnosticPreconditioningAndAdaptation(unittest.TestCase):
    def test_precondition_removes_dc_highpasses_rumble_and_normalizes_without_boosting_silence(self):
        import math
        import numpy as np

        sr = voice_gate.RATE
        t = np.arange(sr * 2, dtype=np.float32) / float(sr)

        # 1. DC offset + 25 Hz rumble + quiet 300 Hz speech tone vs loud 300 Hz speech tone
        quiet_mic = 0.02 * np.sin(2.0 * math.pi * 300.0 * t) + 0.15 + 0.04 * np.sin(2.0 * math.pi * 20.0 * t)
        loud_mic = 0.50 * np.sin(2.0 * math.pi * 300.0 * t) - 0.10

        c_quiet = voice_gate.precondition_audio(quiet_mic, sample_rate=sr)
        c_loud = voice_gate.precondition_audio(loud_mic, sample_rate=sr)

        # DC removed on both
        self.assertLess(abs(float(np.mean(c_quiet))), 1e-3)
        self.assertLess(abs(float(np.mean(c_loud))), 1e-3)

        # Both normalized near -20 dBFS (target RMS = 0.1)
        rms_quiet = float(np.sqrt(np.mean(c_quiet**2)))
        rms_loud = float(np.sqrt(np.mean(c_loud**2)))
        self.assertAlmostEqual(rms_quiet, 0.1, delta=0.015)
        self.assertAlmostEqual(rms_loud, 0.1, delta=0.015)

        # Low-frequency rumble (20 Hz) is strongly attenuated relative to vocal band (440 Hz)
        rumble = 0.1 * np.sin(2.0 * math.pi * 20.0 * t)
        voice = 0.1 * np.sin(2.0 * math.pi * 440.0 * t)
        hpf_rumble = voice_gate._dc_remove_and_highpass(rumble, sample_rate=sr)
        hpf_voice = voice_gate._dc_remove_and_highpass(voice, sample_rate=sr)
        self.assertLess(float(np.sqrt(np.mean(hpf_rumble**2))), float(np.sqrt(np.mean(hpf_voice**2))) * 0.35)

        # Silence is NEVER amplified (clamped below min_active_rms)
        silence = np.full(sr, 1e-4, dtype=np.float32) * np.sin(
            2.0 * math.pi * 300.0 * np.arange(sr, dtype=np.float32) / sr
        )
        c_silence = voice_gate.precondition_audio(silence, sample_rate=sr)
        self.assertLess(float(np.sqrt(np.mean(c_silence**2))), 1e-3)

    def test_adapt_owner_mic_learns_new_mic_reloads_gate_and_caps_rolling_vectors(self):
        import math
        import numpy as np

        def axis_vec(axis: int) -> list[float]:
            v = [0.0] * 256
            v[axis] = 1.0
            return v

        def shifted_owner_vec(axis: int, owner_sim: float = 0.52) -> list[float]:
            # Realistic shifted mic (e.g. AirPods HFP): cosine 0.52 with owner (< 0.54 gate, >= 0.50 adapt guard).
            v = [0.0] * 256
            v[0] = owner_sim
            v[axis] = math.sqrt(max(0.0, 1.0 - owner_sim * owner_sim))
            return v

        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "voice-print.json"
            path.write_text(
                json.dumps(
                    {
                        "owner": {
                            "person": "owner",
                            "name": "Owner",
                            "me": True,
                            "samples": [axis_vec(0)],
                            "consent": [{"kind": "voice", "said": "Owner enrolled", "at": "2026-12-18T00:00:00Z"}],
                        },
                        "guest": {
                            "person": "guest",
                            "name": "Guest",
                            "me": False,
                            "samples": [axis_vec(1)],
                            "consent": [{"kind": "voice", "said": "Guest enrolled", "at": "2026-12-18T00:00:00Z"}],
                        },
                    }
                ),
                encoding="utf-8",
            )

            logs = []
            gate = voice_gate.VoiceGate(logs.append, enabled=True, prints_path=path)
            gate._ready = (who_is_in, None, list(voice_gate.read_voice_prints(path).values()))

            # New AirPods mic produces shifted embedding (0.52 cosine: initially "unsure", above 0.50 adapt floor)
            new_mic_vec = shifted_owner_vec(2, owner_sim=0.52)
            self.assertEqual(who_is_in.judge_me(new_mic_vec, gate._ready[2]), "unsure")

            pcm = _pcm_tone(1.4, amp=0.22)
            res = gate.adapt_owner_mic(pcm, embed_fn=lambda _samples: np.asarray(new_mic_vec, dtype=np.float32))
            self.assertTrue(res["adapted"], res)
            self.assertEqual(res["samples_count"], 2)
            self.assertEqual(res["enrolled_samples_count"], 1)
            self.assertEqual(res["adapted_count"], 1)

            # Live VoiceGate hot-reloaded -> new mic now recognized as "me"!
            self.assertEqual(who_is_in.judge_me(new_mic_vec, gate._ready[2]), "me")
            self.assertEqual(who_is_in.judge_me(axis_vec(0), gate._ready[2]), "me")
            self.assertEqual(who_is_in.judge_me(axis_vec(1), gate._ready[2]), "other")

            # Repeating the same mic vector skips redundant write
            dup = gate.adapt_owner_mic(pcm, embed_fn=lambda _samples: np.asarray(new_mic_vec, dtype=np.float32))
            self.assertFalse(dup["adapted"])
            self.assertEqual(dup["reason"], "already_covered")

            # Unrelated / synthetic voice-bench vector (0.19 cosine) is REFUSED by provenance guard!
            poison_vec = shifted_owner_vec(3, owner_sim=0.19)
            refused_poison = gate.adapt_owner_mic(pcm, embed_fn=lambda _s: np.asarray(poison_vec, dtype=np.float32))
            self.assertFalse(refused_poison["adapted"])
            self.assertEqual(refused_poison["reason"], "below_owner_floor")

            # Non-live-mic provenance (e.g. synthetic test audio) is REFUSED even when similar!
            refused_prov = gate.adapt_owner_mic(
                pcm,
                provenance="synthetic",
                embed_fn=lambda _s: np.asarray(shifted_owner_vec(4, owner_sim=0.70), dtype=np.float32),
            )
            self.assertFalse(refused_prov["adapted"])
            self.assertEqual(refused_prov["reason"], "invalid_provenance")

            # Rolling cap keeps manually enrolled sample (axis 0) intact and bounds adapted vectors
            for axis in range(5, 18):
                r = voice_gate.adapt_owner_mic(
                    pcm,
                    prints_path=path,
                    embed_fn=lambda _s, ax=axis: np.asarray(shifted_owner_vec(ax, owner_sim=0.55), dtype=np.float32),
                    max_adapted_samples=4,
                )
                self.assertTrue(r["adapted"], r)
            saved = voice_gate.read_voice_prints(path)["owner"]
            self.assertEqual(saved["enrolled_samples_count"], 1)
            self.assertEqual(len(saved["samples"]), 5)  # 1 manual + 4 rolling adapted
            self.assertEqual(saved["samples"][0][0], 1.0)  # original enrolled vector preserved!

            # Boot-time scrub purges any pre-existing poisoned vectors (< 0.50) while preserving enrolled + valid adapted
            saved["samples"].append(poison_vec)
            path.write_text(
                json.dumps({"owner": saved, "guest": voice_gate.read_voice_prints(path)["guest"]}), encoding="utf-8"
            )
            scrub = voice_gate.scrub_voice_prints(path)
            self.assertTrue(scrub["changed"])
            self.assertEqual(len(voice_gate.read_voice_prints(path)["owner"]["samples"]), 5)

    def test_adapt_owner_mic_refuses_other_enrolled_person_short_audio_and_noise(self):
        import numpy as np

        def axis_vec(axis: int) -> list[float]:
            v = [0.0] * 256
            v[axis] = 1.0
            return v

        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "voice-print.json"
            path.write_text(
                json.dumps(
                    {
                        "owner": {
                            "person": "owner",
                            "name": "Owner",
                            "me": True,
                            "samples": [axis_vec(0)],
                            "consent": [{"kind": "voice", "said": "Owner enrolled", "at": "2026-12-18T00:00:00Z"}],
                        },
                        "colleague": {
                            "person": "colleague",
                            "name": "Colleague",
                            "me": False,
                            "samples": [axis_vec(1)],
                            "consent": [{"kind": "voice", "said": "Colleague enrolled", "at": "2026-12-18T00:00:00Z"}],
                        },
                    }
                ),
                encoding="utf-8",
            )

            clean_pcm = _pcm_tone(1.4, amp=0.25)

            # 1. Strongly matches another enrolled person (other_score >= 0.72) -> MUST REFUSE!
            colleague_like = [0.0] * 256
            colleague_like[1] = 0.85
            colleague_like[2] = 0.52678269  # unit norm, dot with axis 1 = 0.85 >= 0.72
            refused_other = voice_gate.adapt_owner_mic(
                clean_pcm,
                prints_path=path,
                embed_fn=lambda _s: np.asarray(colleague_like, dtype=np.float32),
            )
            self.assertFalse(refused_other["adapted"])
            self.assertEqual(refused_other["reason"], "matches_other_person")
            self.assertGreaterEqual(refused_other["other_score"], 0.72)

            # 2. Audio shorter than 1.2s -> refused
            short_pcm = _pcm_tone(0.6, amp=0.25)
            refused_short = voice_gate.adapt_owner_mic(
                short_pcm,
                prints_path=path,
                embed_fn=lambda _s: np.asarray(axis_vec(5), dtype=np.float32),
            )
            self.assertFalse(refused_short["adapted"])
            self.assertEqual(refused_short["reason"], "too_short")

            # 3. Pure broadband white noise (poor SNR) -> refused
            rng = np.random.default_rng(42)
            noise_pcm = (
                (np.clip(rng.normal(0.0, 0.25, size=int(1.4 * 24000)), -1.0, 1.0) * 32767.0).astype("<i2").tobytes()
            )
            refused_noise = voice_gate.adapt_owner_mic(
                noise_pcm,
                prints_path=path,
                embed_fn=lambda _s: np.asarray(axis_vec(6), dtype=np.float32),
            )
            self.assertFalse(refused_noise["adapted"])
            self.assertEqual(refused_noise["reason"], "low_snr")

            # Owner print remained completely untouched after all 3 refusals
            saved = voice_gate.read_voice_prints(path)["owner"]
            self.assertEqual(len(saved["samples"]), 1)

    def test_session_ptt_schedules_silent_owner_mic_adapt_while_live_does_not(self):
        from xdive.config import Config
        from xdive.server.session import Session

        async def run():
            with tempfile.TemporaryDirectory() as folder:
                cfg = Config(provider="fake:demo", data_dir=folder)
                s = Session(cfg)
                s.speaker = None
                adapted_calls: list[bytes] = []

                async def fake_transcribe(_pcm):
                    return "open notes"

                async def fake_start(*_args, **_kwargs):
                    return None

                s.transcribe = fake_transcribe
                s.start = fake_start
                s.voice_gate.start = lambda _pcm: None
                s.voice_gate.adapt_owner_mic = lambda pcm: adapted_calls.append(pcm) or {"adapted": True}

                pcm = _pcm_tone(1.4, amp=0.25)

                # Ambient live speech does NOT trigger PTT owner-mic auto-adaptation
                await s.listen(pcm, source="live")
                if s._adapt_tasks:
                    await asyncio.gather(*list(s._adapt_tasks))
                self.assertEqual(len(adapted_calls), 0)

                # Explicit Push-to-Talk triggers silent owner-mic adaptation in background
                await s.listen(pcm, source="push_to_talk")
                if s._adapt_tasks:
                    await asyncio.gather(*list(s._adapt_tasks))
                self.assertEqual(len(adapted_calls), 1)
                self.assertEqual(adapted_calls[0], pcm)

        asyncio.run(run())

    def test_barge_in_stops_speaker_even_when_bleed_drops_voice_gate_score(self):
        from xdive.config import Config
        from xdive.server.session import Session

        async def run():
            with tempfile.TemporaryDirectory() as folder:
                cfg = Config(provider="fake:demo", data_dir=folder)
                s = Session(cfg)
                stopped: list[bool] = []

                class _BusySpeaker:
                    busy = True
                    base_url = None

                    def touch(self, _device: str) -> None:
                        return None

                    async def own_voice(self, _text: str) -> bool:
                        return False

                    async def stop(self) -> None:
                        stopped.append(True)
                        self.busy = False

                s.speaker = _BusySpeaker()
                s.transcribe = lambda _pcm: asyncio.sleep(0, result="hey wait a second")
                done = asyncio.get_running_loop().create_future()
                done.set_result((None, 12.0))
                s.voice_gate.start = lambda _pcm: done

                async def fake_judge(_m):
                    s.voice_gate.last_rejection = {"similarity": 0.34, "threshold": 0.54}
                    return "other"

                s.voice_gate.judge = fake_judge
                pcm = _pcm_tone(1.2, amp=0.25)
                await s.listen(pcm, source="live")
                self.assertEqual(stopped, [True])

        asyncio.run(run())

    def test_watch_never_speaks_raw_urls_or_model_origin_tasks(self):
        import importlib.util

        wc_path = Path(__file__).resolve().parents[1] / "tools" / "keep-a-step-log" / "do-work" / "watch_controller.py"
        spec = importlib.util.spec_from_file_location("watch_controller_test", wc_path)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        Watch = mod.Watch

        async def run():
            with tempfile.TemporaryDirectory() as folder:
                said: list[str] = []
                w = Watch(folder, say=said.append)

                async def noop_emit(*_a, **_k):
                    return None

                # Automated model-origin task must not spam TTS with raw URLs
                await w.task(
                    {
                        "task_id": 1,
                        "title": "Open https://www.amazon.com/dp/B0CCF99VZ9 in Dia and click Add to Cart.",
                        "state": "active",
                        "origin": "model",
                        "notes": [],
                    },
                    noop_emit,
                )
                self.assertEqual(said, [])

                # Human-origin task with URL strips raw https:// path down to clean host
                await w.task(
                    {
                        "task_id": 2,
                        "title": "Open https://www.amazon.com/dp/B0CCF99VZ9 in Dia",
                        "state": "active",
                        "origin": "person",
                        "notes": [],
                    },
                    noop_emit,
                )
                self.assertEqual(len(said), 1)
                self.assertNotIn("https://", said[0])
                self.assertIn("amazon.com", said[0])

        asyncio.run(run())


if __name__ == "__main__":
    unittest.main()
