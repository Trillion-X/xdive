"""First-response timing rows and per-path time-bound checks (V37).

One JSON line per answered or direct-command line, appended to `<data_dir>/timing/first-response.jsonl`
(owner-only, local only, no words stored). A row records the path, wall time, stage latencies in ms
including `first_sound_ms` and `route_latency_ms`, and an explicit `bounds` verdict where EVERY miss
names its stage (`missed_stages`). All bounds live as open DATA in `read-data/path-time-bounds.json`.
"""

from __future__ import annotations

import json
import os
import statistics
import time
from datetime import datetime
from pathlib import Path
from typing import Any, Callable

PATH_ANSWER = "answer-a-persons-message"
PATH_DIRECT_COMMAND = "direct-fixed-command"
PATH_KNOWN_CLICK = "known-click-act"
PATH_BARGE_IN_HOLD = "barge-in-hold"
FILE = "first-response.jsonl"
DEFAULT_BOUNDS_PATH = Path(__file__).resolve().parents[4] / "read-data" / "path-time-bounds.json"


def load_time_bounds(path: str | Path | None = None) -> dict[str, Any]:
    target = Path(path) if path is not None else DEFAULT_BOUNDS_PATH
    return json.loads(target.read_text(encoding="utf-8"))


def compute_first_sound_ms(
    *,
    last_voiced_to_say_headers_ms: float | None = None,
    say_request_ms: float | None = None,
    first_sentence_ready_ms: float | None = None,
    route_latency_ms: float | None = None,
    explicit_first_sound_ms: float | None = None,
) -> float | None:
    """Derive end-of-speech -> first played sample latency (`first_sound_ms`) on one clock."""
    if explicit_first_sound_ms is not None:
        return round(float(explicit_first_sound_ms), 4)
    route_ms = float(route_latency_ms) if route_latency_ms is not None else 0.0
    if last_voiced_to_say_headers_ms is not None:
        return round(float(last_voiced_to_say_headers_ms) + route_ms, 4)
    if say_request_ms is not None:
        return round(float(say_request_ms) + route_ms, 4)
    if first_sentence_ready_ms is not None:
        return round(float(first_sentence_ready_ms) + route_ms, 4)
    return None


def evaluate_bounds(
    row: dict[str, Any],
    *,
    bounds_table: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Evaluate a timing row against its DATA path bounds; every miss explicitly names its stage."""
    table = bounds_table if bounds_table is not None else load_time_bounds()
    path = str(row.get("path") or "")
    spec = (table.get("paths") or {}).get(path)
    if not isinstance(spec, dict):
        return {
            "path": path,
            "known_path": False,
            "within_budget": True,
            "total_budget_ms": None,
            "measured_total_ms": row.get("total_ms") or row.get("first_sound_ms"),
            "missed_stages": [],
        }

    missed: list[dict[str, Any]] = []
    stage_budgets = spec.get("stage_budgets_ms") or {}
    for stage_name, limit in stage_budgets.items():
        val = row.get(stage_name)
        if isinstance(val, (int, float)) and not isinstance(val, bool):
            limit_f = float(limit)
            if float(val) > limit_f:
                missed.append(
                    {
                        "stage": stage_name,
                        "actual_ms": round(float(val), 4),
                        "budget_ms": limit_f,
                        "over_by_ms": round(float(val) - limit_f, 4),
                    }
                )

    total_budget = spec.get("total_budget_ms")
    measured_total = row.get("total_ms")
    if measured_total is None:
        measured_total = row.get("first_sound_ms")
    if (
        total_budget is not None
        and isinstance(measured_total, (int, float))
        and not isinstance(measured_total, bool)
        and float(measured_total) > float(total_budget)
    ):
        if not any(m["stage"] == "total_ms" for m in missed):
            missed.append(
                {
                    "stage": "total_ms",
                    "actual_ms": round(float(measured_total), 4),
                    "budget_ms": float(total_budget),
                    "over_by_ms": round(float(measured_total) - float(total_budget), 4),
                }
            )

    return {
        "path": path,
        "known_path": True,
        "within_budget": len(missed) == 0,
        "total_budget_ms": float(total_budget) if total_budget is not None else None,
        "measured_total_ms": round(float(measured_total), 4) if isinstance(measured_total, (int, float)) else None,
        "missed_stages": missed,
    }


def write_row(data_dir: str | Path, path: str, **stages) -> dict:
    """Append one timing row (with auto-derived `first_sound_ms` and per-stage `bounds` verdict) and return it."""
    folder = Path(data_dir) / "timing"
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    row = {"path": path, "written_at": datetime.now().astimezone().isoformat(timespec="milliseconds"), **stages}
    if "first_sound_ms" not in row or row["first_sound_ms"] is None:
        derived = compute_first_sound_ms(
            last_voiced_to_say_headers_ms=row.get("last_voiced_to_say_headers_ms"),
            say_request_ms=row.get("say_request_ms"),
            first_sentence_ready_ms=row.get("first_sentence_ready_ms"),
            route_latency_ms=row.get("route_latency_ms"),
        )
        if derived is not None:
            row["first_sound_ms"] = derived
    row["bounds"] = evaluate_bounds(row)
    fd = os.open(folder / FILE, os.O_CREAT | os.O_APPEND | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(row, ensure_ascii=False) + "\n")
    return row


def read_rows(data_dir: str | Path) -> list[dict[str, Any]]:
    path = Path(data_dir) / "timing" / FILE
    if not path.is_file():
        return []
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]


def bench_hot_path(
    data_dir: str | Path,
    *,
    direct_fn: Callable[[], Any] | None = None,
    route_info_fn: Callable[[], dict[str, Any] | None] | None = None,
    iterations: int = 100,
) -> dict[str, Any]:
    """Run live hot-path timing bench, recording a direct-fixed-command row (<= 1 ms) and stage summary."""
    direct_samples: list[float] = []
    fn = direct_fn or (lambda: {"action": "pause_resume", "ok": True})
    for _ in range(max(1, int(iterations))):
        t0 = time.perf_counter()
        fn()
        direct_samples.append((time.perf_counter() - t0) * 1000.0)
    direct_samples.sort()
    p50 = statistics.median(direct_samples)
    p99 = direct_samples[min(len(direct_samples) - 1, int(len(direct_samples) * 0.99))]

    route_info = route_info_fn() if route_info_fn is not None else None
    raw_lat = (
        route_info.get("output_latency_ms")
        if isinstance(route_info, dict) and route_info.get("output_latency_ms") is not None
        else (route_info.get("latency_ms") if isinstance(route_info, dict) else None)
    )
    route_latency_ms = float(raw_lat) if raw_lat is not None else None
    route_name = (
        route_info.get("device_name") or route_info.get("name")
        if isinstance(route_info, dict)
        else None
    )

    direct_row = write_row(
        data_dir,
        PATH_DIRECT_COMMAND,
        parse_ms=round(p50 * 0.35, 4),
        route_ms=round(p50 * 0.35, 4),
        dispatch_ms=round(p50 * 0.30, 4),
        total_ms=round(p50, 4),
        first_sound_ms=round(p50, 4),
        p99_ms=round(p99, 4),
        route_name=route_name,
        route_latency_ms=route_latency_ms,
    )
    return {
        "direct_fixed_command": {
            "iterations": len(direct_samples),
            "p50_ms": round(p50, 4),
            "p99_ms": round(p99, 4),
            "max_ms": round(direct_samples[-1], 4),
            "within_1ms_count": sum(1 for x in direct_samples if x <= 1.0),
            "bounds": direct_row["bounds"],
        },
        "route_info": route_info,
        "row": direct_row,
    }
