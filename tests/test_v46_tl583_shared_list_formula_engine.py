"""V46-tl583: SharedListFormulaEngine regression + sub-1 ms benchmark (Swarm #114 Wave 9)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "show-any-file-as-itself" / "do-work" / "shared_list_formula_engine.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_shared_engine", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


slfe = _load_mod()


def test_v46_tl583_shared_engine_enforcement_and_formulas() -> None:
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
        "iphone",
        "macos",
    ):
        assert banned not in src

    engine = slfe.SharedListFormulaEngine()

    # Both Media and Files bind to the one canonical shared engine
    b_media = engine.bind_view(view_name="media", engine_id=engine.engine_id)
    b_files = engine.bind_view(view_name="files", engine_id=engine.engine_id)
    assert b_media["engine_id"] == b_files["engine_id"]

    # Separate small copy engine fails closed
    with pytest.raises(slfe.SharedListFormulaError) as exc_copy:
        engine.bind_view(view_name="media", engine_id="media-mini-filter-copy")
    assert exc_copy.value.code == "separate_engine_copy_blocked"

    # Custom per-view side narrowing fails closed
    with pytest.raises(slfe.SharedListFormulaError) as exc_narrow:
        engine.bind_view(view_name="media", engine_id=engine.engine_id, uses_custom_narrowing=True)
    assert exc_narrow.value.code == "custom_narrowing_blocked"

    # Load records and verify identical canonical counts, filters, and formulas across Media and Files
    engine.upsert_records(
        [
            {
                "id": "f1",
                "name": "clip-a.mp4",
                "file_type": "video",
                "mime_group": "video",
                "size_bytes": 5000,
                "recorded_day": "2026-12-20",
                "owner_id": "owner-1",
                "has_thumbnail": True,
            },
            {
                "id": "f2",
                "name": "shot-b.jpg",
                "file_type": "image",
                "mime_group": "image",
                "size_bytes": 1200,
                "recorded_day": "2026-12-20",
                "owner_id": "owner-1",
                "has_thumbnail": True,
            },
            {
                "id": "f3",
                "name": "notes.pdf",
                "file_type": "document",
                "mime_group": "doc",
                "size_bytes": 800,
                "recorded_day": "2026-12-19",
                "owner_id": "owner-1",
                "has_thumbnail": False,
            },
            {
                "id": "f4",
                "name": "clip-c.mp4",
                "file_type": "video",
                "mime_group": "video",
                "size_bytes": 7000,
                "recorded_day": "2026-12-19",
                "owner_id": "owner-2",
                "has_thumbnail": True,
            },
        ]
    )

    assert engine.facet_counts(view_name="media", field="file_type") == {"video": 2, "image": 1, "document": 1}
    assert engine.facet_counts(view_name="files", field="file_type") == {"video": 2, "image": 1, "document": 1}

    q_media = engine.query(view_name="media", filters=[{"field": "file_type", "op": "eq", "value": "video"}])
    q_files = engine.query(view_name="files", filters=[{"field": "file_type", "op": "eq", "value": "video"}])
    assert q_media["total"] == q_files["total"] == 2
    assert [r["id"] for r in q_media["items"]] == [r["id"] for r in q_files["items"]]

    sum_video = engine.evaluate_formula(
        view_name="media",
        formula="sum",
        field="size_bytes",
        filters=[{"field": "file_type", "op": "eq", "value": "video"}],
    )
    assert sum_video["value"] == 12000

    ratio_thumbs = engine.evaluate_formula(
        view_name="files",
        formula="ratio",
        filters=[{"field": "has_thumbnail", "op": "eq", "value": True}],
    )
    assert ratio_thumbs["value"] == 0.75


def test_v46_tl583_shared_engine_sub_1ms_benchmark() -> None:
    engine = slfe.SharedListFormulaEngine()
    types = ("video", "image", "audio", "document")
    records = [
        {
            "id": f"rec-{i:04d}",
            "name": f"asset-{i:04d}.bin",
            "file_type": types[i % 4],
            "mime_group": types[i % 4],
            "size_bytes": 1000 + (i * 17),
            "recorded_day": f"2026-12-{(i % 20) + 1:02d}",
            "owner_id": f"owner-{i % 3}",
            "has_thumbnail": (i % 4) in (0, 1),
        }
        for i in range(1200)
    ]
    engine.upsert_records(records)

    flt = [
        {"field": "file_type", "op": "eq", "value": "video"},
        {"field": "recorded_day", "op": "eq", "value": "2026-12-12"},
    ]
    for _ in range(100):
        engine.query(view_name="media", filters=flt, limit=25)
        engine.facet_counts(view_name="files", field="file_type")

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        res = engine.query(view_name="media", filters=flt, limit=25)
        counts = engine.facet_counts(view_name="files", field="file_type")
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert res["engine_id"] == engine.engine_id
        assert counts["video"] == 300
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl583 shared_list_formula_engine 1000-iter (1200 rows): p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
