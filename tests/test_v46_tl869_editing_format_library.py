"""V46-tl869: EditingFormatLibrary regression + sub-1 ms benchmark (Swarm #113 Wave 8)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "audio-transcription" / "do-work" / "editing_format_library.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_editing_format_library", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


efl = _load_mod()


def _build_3500_rows() -> list[dict]:
    """Build 1,861 editing_technique + 1,358 content_format + 281 teaching = 3,500 sourced rows."""
    rows: list[dict] = []
    tech_tags = ["j-cut", "l-cut", "match-cut", "whip-pan", "speed-ramp", "freeze-frame"]
    for i in range(1861):
        rows.append(
            {
                "row_id": f"tech-{i:04d}",
                "row_kind": "editing_technique",
                "title": f"Cut Pattern {i:04d}",
                "summary": f"Technique {i:04d} applying rhythmic audio lead before visual cut.",
                "source_ref": f"source:archive-study-{i % 80:02d}",
                "recorded_at": "2026-12-20T12:00:00Z",
                "tags": [tech_tags[i % len(tech_tags)], f"cluster-{i % 40}", "short-form"],
            }
        )
    fmt_tags = ["breakdown", "story-arc", "comparison", "myth-bust", "case-study"]
    for i in range(1358):
        rows.append(
            {
                "row_id": f"fmt-{i:04d}",
                "row_kind": "content_format",
                "title": f"Format Blueprint {i:04d}",
                "summary": f"Structure {i:04d} moving from visual claim to proof beat.",
                "source_ref": f"source:format-study-{i % 60:02d}",
                "recorded_at": "2026-12-20T12:05:00Z",
                "tags": [fmt_tags[i % len(fmt_tags)], f"cluster-{i % 40}", "retention"],
            }
        )
    for i in range(281):
        rows.append(
            {
                "row_id": f"teach-{i:04d}",
                "row_kind": "teaching",
                "title": f"Editing Principle {i:04d}",
                "summary": f"Principle {i:04d} on pacing clarity and visual continuity.",
                "source_ref": f"source:creator-notes-{i % 25:02d}",
                "recorded_at": "2026-12-20T12:10:00Z",
                "tags": ["pacing", f"cluster-{i % 20}", "craft"],
            }
        )
    return rows


def test_v46_tl869_indexes_thousands_of_sourced_rows_and_blocks_unsourced(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "claude",
        "codex",
        "openai",
        "anthropic",
        "jibran",
        "brian",
        "apple",
        "freefall",
        "trillion",
        "youtube",
        "kallaway",
        "sonduck",
    ):
        assert banned not in src

    lib = efl.EditingFormatLibrary(_build_3500_rows())
    assert lib.total_rows == 3500
    counts = lib.counts_by_kind()
    assert counts["editing_technique"] == 1861
    assert counts["content_format"] == 1358
    assert counts["teaching"] == 281

    hit = lib.query(row_kind="editing_technique", tags=["j-cut", "cluster-0"], limit=5)
    assert hit["match_count"] >= 1
    assert all(r["source_ref"].startswith("source:") for r in hit["rows"])

    # Missing source_ref fails closed
    with pytest.raises(efl.EditingLibraryError) as exc_src:
        lib.add_row(
            {
                "row_id": "bad-001",
                "row_kind": "teaching",
                "title": "Unsourced tip",
                "summary": "No source provided.",
                "recorded_at": "2026-12-20T12:00:00Z",
            }
        )
    assert exc_src.value.code == "missing_source_provenance"

    # Duplicate content fails closed
    with pytest.raises(efl.EditingLibraryError) as exc_dup:
        lib.add_row(
            {
                "row_id": "dup-001",
                "row_kind": "editing_technique",
                "title": "Cut Pattern 0000",
                "summary": "Technique 0000 applying rhythmic audio lead before visual cut.",
                "source_ref": "source:archive-study-00",
                "recorded_at": "2026-12-20T12:00:00Z",
            }
        )
    assert exc_dup.value.code == "duplicate_content_row"

    # Save & reload small subset round-trip
    small = efl.EditingFormatLibrary(_build_3500_rows()[:25])
    out_file = tmp_path / "library.json"
    small.save_json(out_file)
    reloaded = efl.EditingFormatLibrary.load_json(out_file)
    assert reloaded.total_rows == 25


def test_v46_tl869_editing_format_library_sub_1ms_benchmark() -> None:
    lib = efl.EditingFormatLibrary(_build_3500_rows())
    queries = [
        ("editing_technique", ["j-cut", "cluster-0"]),
        ("content_format", ["breakdown", "cluster-5"]),
        ("teaching", ["pacing", "cluster-2"]),
        ("editing_technique", ["match-cut", "cluster-12"]),
    ]
    for j in range(100):
        rk, tg = queries[j % len(queries)]
        lib.query(row_kind=rk, tags=tg, limit=5)

    samples_ms: list[float] = []
    for j in range(1000):
        rk, tg = queries[j % len(queries)]
        t0 = time.perf_counter()
        res = lib.query(row_kind=rk, tags=tg, limit=5)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert res["match_count"] >= 1
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl869 editing_format_library (3500 rows) 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
