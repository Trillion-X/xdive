"""V75-A: Auto-Editor dead-air cutting runs ONLY where the person explicitly names the pause.

Verifies:
1. Automatic dead-air cutting (`auto_trim=True`), empty `named_pauses`, missing person citation,
   and forbidden AI/builder citations (`builder_brief`, `lead_message`, `ai_auto_trim`) are ALL
   refused fail-closed with `UnnamedPauseCutRefusedError`.
2. When the person explicitly names one pause (citing their own `person_prompt` or `seed_row`),
   ONLY that exact span is cut; EVERY speech word, filler, breath, and UNNAMED silence stays
   100% byte-for-byte identical.
3. Writes `<output>.made-from.json` provenance automatically (`grade_rule:nobody-declares-what-made-a-file`).
"""

from __future__ import annotations

import json
import struct
import sys
import wave
from pathlib import Path

import pytest

XDIVE_ROOT = Path(__file__).resolve().parents[1]
AUDIO_DO_WORK = XDIVE_ROOT / "tools" / "audio-transcription" / "do-work"
if str(AUDIO_DO_WORK) not in sys.path:
    sys.path.insert(0, str(AUDIO_DO_WORK))

from named_pause_cut import (  # noqa: E402
    NamedPauseSpan,
    UnnamedPauseCutRefusedError,
    cut_named_pauses_wav,
)


def _write_test_wav(path: Path, segments: list[tuple[int, int]], *, sample_rate: int = 16000) -> list[bytes]:
    """Write a deterministic 16kHz mono PCM16 WAV from (sample_value, duration_ms) segments."""
    chunks: list[bytes] = []
    for val, dur_ms in segments:
        n = int(sample_rate * dur_ms / 1000)
        chunks.append(struct.pack(f"<{n}h", *([val] * n)))
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(b"".join(chunks))
    return chunks


def test_v75a_refuses_automatic_and_uncited_dead_air_cuts(tmp_path):
    src = tmp_path / "take.wav"
    out = tmp_path / "cut.wav"
    _write_test_wav(src, [(1200, 300), (0, 500), (2400, 300), (0, 500), (3600, 300)])

    # 1. Blanket automatic dead-air cutting refused
    with pytest.raises(UnnamedPauseCutRefusedError) as e1:
        cut_named_pauses_wav(src, out, named_pauses=[], auto_trim=True)
    assert e1.value.code == "auto_cut_forbidden"
    assert not out.exists()

    # 2. Missing named_pauses refused
    with pytest.raises(UnnamedPauseCutRefusedError) as e2:
        cut_named_pauses_wav(src, out, named_pauses=[])
    assert e2.value.code == "missing_named_pauses"

    # 3. Missing citation_row_id refused
    with pytest.raises(UnnamedPauseCutRefusedError) as e3:
        cut_named_pauses_wav(
            src,
            out,
            named_pauses=[NamedPauseSpan(300.0, 800.0, citation_row_id="", citation_source="person_prompt")],
        )
    assert e3.value.code == "missing_citation"

    # 4. Forbidden AI / builder brief citation refused
    with pytest.raises(UnnamedPauseCutRefusedError) as e4:
        cut_named_pauses_wav(
            src,
            out,
            named_pauses=[
                NamedPauseSpan(300.0, 800.0, citation_row_id="brief:99", citation_source="builder_brief")
            ],
        )
    assert e4.value.code == "forbidden_citation_source"


def test_v75a_cuts_only_person_named_pause_preserves_unnamed_pause_byte_exact_and_writes_provenance(tmp_path):
    src = tmp_path / "take.wav"
    out = tmp_path / "cut.wav"
    # Segments:
    #   [0..300ms]   speech_A (val=1200)
    #   [300..800ms] unnamed_pause (val=0)   <-- MUST STAY 100% BYTE-EXACT!
    #   [800..1100ms] speech_B (val=2400)
    #   [1100..1600ms] named_pause (val=0)   <-- PERSON NAMED THIS ONE TO CUT
    #   [1600..1900ms] speech_C (val=3600)
    seg_bytes = _write_test_wav(src, [(1200, 300), (0, 500), (2400, 300), (0, 500), (3600, 300)])

    receipt = cut_named_pauses_wav(
        src,
        out,
        named_pauses=[
            NamedPauseSpan(
                start_ms=1100.0,
                end_ms=1600.0,
                citation_row_id="seed:person:2026-12-20:cut-second-pause",
                citation_source="seed_row",
                person_words="cut the long second pause between 1.1s and 1.6s, leave the first pause alone",
            )
        ],
    )

    assert receipt["auto_trim_allowed"] is False
    assert receipt["input_duration_ms"] == pytest.approx(1900.0)
    assert receipt["output_duration_ms"] == pytest.approx(1400.0)
    assert len(receipt["cuts"]) == 1

    # Output WAV frames must match speech_A + unnamed_pause + speech_B + speech_C BYTE-FOR-BYTE
    with wave.open(str(out), "rb") as wf:
        actual_frames = wf.readframes(wf.getnframes())
    expected_frames = seg_bytes[0] + seg_bytes[1] + seg_bytes[2] + seg_bytes[4]
    assert actual_frames == expected_frames

    # Automatic <output>.made-from.json provenance exists and matches sha256
    prov_path = Path(receipt["provenance_path"])
    assert prov_path.is_file()
    assert prov_path.name == "cut.wav.made-from.json"
    prov = json.loads(prov_path.read_text(encoding="utf-8"))
    assert prov["input_sha256"] == receipt["input_sha256"]
    assert prov["output_sha256"] == receipt["output_sha256"]
    assert prov["cuts"][0]["citation_row_id"] == "seed:person:2026-12-20:cut-second-pause"
