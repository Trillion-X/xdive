"""A click on a label the screen already shows, with no model (V12-3 + V75-C AX ref press).

The rule is the first tier of a computer-use escalation ladder from the computer-use survey: one
accessibility element whose text is the label, and nothing else matches. It is restated here in
plain local element matching; no code is copied. Returns the element number only when exactly one enabled
element carries that text, so an ambiguous label goes to the model instead of being guessed.

V75-C extends this known-click path with ``known_ref_press()``: pressing the matched element directly
via its accessibility ``ref`` (``AXPress``) while strictly excluding global coordinate clicks.
Policy parameters live as open BUDAG DATA in ``read-data/known-click.json``.
"""

from __future__ import annotations

import json
import os
import re
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable

from .. import _runtime

TEXT_KEYS = _runtime.load_sibling_file("elements", "read-what-is-on-screen", "do-work/elements.py").TEXT_KEYS
_AX_MOD = _runtime.load_sibling_file(
    "ax_v75c", "operate-a-computer-screen", "do-work/operate_a_computer_screen/ax.py"
)
GlobalCoordinateClickExcludedError = _AX_MOD.GlobalCoordinateClickExcludedError

_TOOL_ROOT = Path(__file__).resolve().parents[4]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "known-click.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None

_CLICK = re.compile(
    r'^\s*(click|press|tap)\s+(?:the\s+)?(?P<q>["“])?(?P<label>.+?)(?(q)["”"])\s*(?:button)?\s*$',
    re.I,
)
_REF_ID = re.compile(r'^\s*(?:click|press|tap)\s+(?:#|ref:)(?P<id>\d+)\s*$', re.I)


def load_known_click_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    """Load open BUDAG DATA from ``read-data/known-click.json`` (mtime-cached)."""
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _norm(s: str) -> str:
    return " ".join(s.split()).casefold()


def _match_candidates(text: str, table) -> tuple[list[int], list[int], str]:
    """Return ``(enabled_hits, disabled_hits, matched_label)`` for a click command."""
    if table is None:
        return [], [], ""
    ref_m = _REF_ID.match(text)
    if ref_m:
        num = int(ref_m.group("id"))
        el = table.elements.get(num)
        if el is None:
            return [], [], f"#{num}"
        if el.get("enabled") is False:
            return [], [num], f"#{num}"
        return [num], [], f"#{num}"
    m = _CLICK.match(text)
    if not m:
        return [], [], ""
    label = m.group("label")
    want = _norm(label)
    enabled_hits: list[int] = []
    disabled_hits: list[int] = []
    for n, el in table.elements.items():
        matched = False
        for k in TEXT_KEYS:
            v = el.get(k)
            if isinstance(v, str) and _norm(v) == want:
                matched = True
                break
        if matched:
            if el.get("enabled") is False:
                disabled_hits.append(n)
            else:
                enabled_hits.append(n)
    return enabled_hits, disabled_hits, label


def known_element(text: str, table) -> int | None:
    enabled_hits, _, _ = _match_candidates(text, table)
    return enabled_hits[0] if len(enabled_hits) == 1 else None


@dataclass(frozen=True)
class KnownClickResult:
    pressed: bool
    element_id: int | None
    label: str
    method: str
    elapsed_ms: float
    budget_ms: float
    within_budget: bool
    reason: str
    used_global_coords: bool


def known_ref_press(
    text: str,
    table,
    *,
    ax_press_fn: Callable[[Any], bool] | None = None,
    policy: dict[str, Any] | None = None,
    allow_coordinate_fallback: bool = False,
) -> KnownClickResult:
    """V75-C ref press under V12 known-click path (global coordinate clicks strictly excluded).

    Resolves a unique enabled element in ``table`` by label or ``#id`` / ``ref:<id>``, checks
    role pressability and live AX ``ref``, and invokes ``ax.press_ref`` directly without ever
    posting a global mouse/coordinate event.
    """
    t0 = time.perf_counter_ns()
    cfg = policy if policy is not None else load_known_click_policy()
    budget_ms = float(cfg.get("v12_known_click_budget_ms", 16.0))
    method = str(cfg.get("method", "ax_ref_press"))

    if allow_coordinate_fallback or cfg.get("allow_global_coordinate_click", False):
        raise GlobalCoordinateClickExcludedError(
            cfg.get("refusal_reasons", {}).get(
                "global_click_excluded",
                "Global coordinate clicks are excluded under the V75-C AX ref-press path.",
            )
        )

    enabled_hits, disabled_hits, label = _match_candidates(text, table)
    if len(enabled_hits) > 1:
        elapsed_ms = (time.perf_counter_ns() - t0) / 1_000_000.0
        return KnownClickResult(
            pressed=False,
            element_id=None,
            label=label,
            method=method,
            elapsed_ms=elapsed_ms,
            budget_ms=budget_ms,
            within_budget=elapsed_ms <= budget_ms,
            reason="ambiguous",
            used_global_coords=False,
        )
    if not enabled_hits:
        elapsed_ms = (time.perf_counter_ns() - t0) / 1_000_000.0
        return KnownClickResult(
            pressed=False,
            element_id=disabled_hits[0] if len(disabled_hits) == 1 else None,
            label=label,
            method=method,
            elapsed_ms=elapsed_ms,
            budget_ms=budget_ms,
            within_budget=elapsed_ms <= budget_ms,
            reason="disabled" if disabled_hits else "not_found",
            used_global_coords=False,
        )

    eid = enabled_hits[0]
    el = table.elements[eid]
    pressable = {str(r) for r in cfg.get("pressable_roles", ())}
    role = el.get("role")
    if role and pressable and str(role) not in pressable:
        elapsed_ms = (time.perf_counter_ns() - t0) / 1_000_000.0
        return KnownClickResult(
            pressed=False,
            element_id=eid,
            label=label,
            method=method,
            elapsed_ms=elapsed_ms,
            budget_ms=budget_ms,
            within_budget=elapsed_ms <= budget_ms,
            reason="role_not_pressable",
            used_global_coords=False,
        )

    ok, reason = _AX_MOD.press_ref(
        el,
        fixture_press=ax_press_fn,
        allow_coordinate_fallback=False,
    )
    elapsed_ms = (time.perf_counter_ns() - t0) / 1_000_000.0
    return KnownClickResult(
        pressed=ok,
        element_id=eid,
        label=label,
        method=method,
        elapsed_ms=elapsed_ms,
        budget_ms=budget_ms,
        within_budget=elapsed_ms <= budget_ms,
        reason=reason,
        used_global_coords=False,
    )
