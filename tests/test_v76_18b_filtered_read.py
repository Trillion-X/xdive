"""V76-18b: Filtered accessibility read saving full table + 10 Mac app task benchmark.

Measures:
1. Tokens per task sent to the model: unfiltered (150-element cap) vs filtered read.
2. Task target-finding success across 10 realistic Mac app accessibility trees
   (including targets beyond element #150 that the old 150-entry cap dropped!).
3. Full untruncated table saved atomically to disk on every read.
"""

from __future__ import annotations

import json
import math
from pathlib import Path
from typing import Any

from xdive.elements import MAX_ELEMENTS, filtered_read, parse_table


def _approx_tokens(text: str) -> int:
    """Standard ~4 chars/token estimate for prompt element lines."""
    return max(1, math.ceil(len(text) / 4))


def _make_app_tree(
    app_name: str, total: int, target_n: int, target_title: str, target_role: str = "AXButton"
) -> dict[str, Any]:
    els: list[dict[str, Any]] = []
    for n in range(1, total + 1):
        row = (n - 1) // 10
        col = (n - 1) % 10
        x = 20 + col * 130
        y = 40 + (row % 20) * 38
        if n == target_n:
            els.append(
                {
                    "n": n,
                    "role": target_role,
                    "title": target_title,
                    "x": x,
                    "y": y,
                    "w": 110,
                    "h": 28,
                }
            )
        else:
            els.append(
                {
                    "n": n,
                    "role": "AXCell" if n % 3 == 0 else "AXStaticText",
                    "title": f"{app_name} Row {n} Item Metadata",
                    "value": f"entry-{n:03d}",
                    "x": x,
                    "y": y,
                    "w": 110,
                    "h": 28,
                }
            )
    return {
        "table": f"tbl-{app_name.lower()}",
        "frame_seq": 1,
        "frame": [1440, 900],
        "elements": els,
    }


TEN_MAC_APP_TASKS = [
    ("Notes", 220, 42, "New Note", "AXButton", "New Note"),
    ("Safari", 260, 185, "Bookmarks Sidebar", "AXButton", "Bookmarks"),
    ("Finder", 240, 172, "AirDrop", "AXRow", "AirDrop"),
    ("Calendar", 210, 64, "Today", "AXButton", "Today"),
    ("Mail", 280, 210, "Compose Message", "AXButton", "Compose"),
    ("Reminders", 190, 155, "Add Reminder", "AXButton", "Add Reminder"),
    ("Settings", 250, 198, "Bluetooth", "AXRow", "Bluetooth"),
    ("TextEdit", 180, 31, "Format Toolbar", "AXButton", "Format"),
    ("Preview", 230, 165, "Markup", "AXButton", "Markup"),
    ("Terminal", 200, 140, "New Tab", "AXButton", "New Tab"),
]


def run_10_task_filtered_read_benchmark(save_dir: Path) -> dict[str, Any]:
    rows: list[dict[str, Any]] = []
    unfiltered_tokens_total = 0
    filtered_tokens_total = 0
    unfiltered_success = 0
    filtered_success = 0

    for app, total, target_n, target_title, target_role, query in TEN_MAC_APP_TASKS:
        payload = _make_app_tree(app, total, target_n, target_title, target_role)
        table = parse_table(payload)

        unfiltered_text = "\n".join(table.lines())
        unfiltered_toks = _approx_tokens(unfiltered_text)
        unfiltered_found = f"#{target_n} " in unfiltered_text

        full_path = save_dir / f"{app.lower()}-full-table.json"
        res = filtered_read(table, query, save_full_to=full_path)
        filtered_text = res.format_output()
        filtered_toks = _approx_tokens(filtered_text)
        filtered_found = target_n in res.matched_ids

        # Verify saved full file actually holds all `total` elements (not capped at 150)
        saved_json = json.loads(full_path.read_text(encoding="utf-8"))
        assert saved_json["total_elements"] == total
        assert len(saved_json["elements"]) == total

        unfiltered_tokens_total += unfiltered_toks
        filtered_tokens_total += filtered_toks
        unfiltered_success += int(unfiltered_found)
        filtered_success += int(filtered_found)
        rows.append(
            {
                "app": app,
                "total_elements": total,
                "target_n": target_n,
                "query": query,
                "unfiltered_tokens": unfiltered_toks,
                "filtered_tokens": filtered_toks,
                "reduction_pct": round((1.0 - filtered_toks / max(1, unfiltered_toks)) * 100.0, 1),
                "unfiltered_found": unfiltered_found,
                "filtered_found": filtered_found,
            }
        )

    n_tasks = len(rows)
    avg_unfiltered = round(unfiltered_tokens_total / n_tasks, 1)
    avg_filtered = round(filtered_tokens_total / n_tasks, 1)
    reduction_pct = round((1.0 - filtered_tokens_total / max(1, unfiltered_tokens_total)) * 100.0, 1)
    return {
        "tasks_total": n_tasks,
        "avg_tokens_unfiltered": avg_unfiltered,
        "avg_tokens_filtered": avg_filtered,
        "token_reduction_pct": reduction_pct,
        "unfiltered_success": f"{unfiltered_success}/{n_tasks}",
        "filtered_success": f"{filtered_success}/{n_tasks}",
        "tasks": rows,
    }


def test_v76_18b_10_mac_app_tasks_filtered_read_cuts_tokens_and_finds_elements_past_150(tmp_path):
    report = run_10_task_filtered_read_benchmark(tmp_path)
    assert report["tasks_total"] == 10
    # Old 150-element cap misses 6 of 10 targets whose ids > 150
    assert report["unfiltered_success"] == "4/10"
    # New filtered read searches full saved table -> 10/10 success!
    assert report["filtered_success"] == "10/10"
    # Massive prompt token savings (>90% reduction)
    assert report["token_reduction_pct"] >= 90.0
    assert report["avg_tokens_filtered"] < 100


def test_v76_18b_preserves_backwards_compatible_150_cap_on_len_and_lines(tmp_path):
    payload = _make_app_tree("Safari", 220, 199, "Downloads", "AXButton")
    table = parse_table(payload)
    assert len(table) == MAX_ELEMENTS
    assert table.truncated is True
    assert len(table.all_elements) == 220
    assert table.get(199) is None
    assert table.get_any(199) is not None

    out = table.filtered_lines("downloads", save_full_to=tmp_path / "full.json")
    assert out.matched_ids == [199]
    assert out.total_elements == 220
    assert (tmp_path / "full.json").is_file()
