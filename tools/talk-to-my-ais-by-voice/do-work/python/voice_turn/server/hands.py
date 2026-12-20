"""His hands win. An act line waits out a person's mouse or key input, then refuses.

Windows: 1.5 s busy after a human key, click or scroll (computer-use survey, hands-lease rule; brain/loop.py:2276).
Poll: 50 ms (the same survey rule re-reads the focus every 50 ms).
Freshness: the client reports `human_idle_s` in client.state. A report is a snapshot, so the client must
send a new one while the person is typing or moving the mouse; a stale report would make the wait below
end early. Until the Mac client reports the field, human_idle_s() is None and hands_free() returns True.
"""

import asyncio
import json
import os
import time
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any, Callable

from .. import _runtime

_TOOL_ROOT = Path(__file__).resolve().parents[4]
DEFAULT_HANDS_SPEED_POLICY_PATH = _TOOL_ROOT / "read-data" / "hands-speed-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


def load_hands_speed_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    """Load open BUDAG DATA policy from ``read-data/hands-speed-policy.json`` (mtime-cached)."""
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_HANDS_SPEED_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _cursor_rows():
    return _runtime.get('cursor_rows') or _runtime.load_sibling_file('cursor_rows', 'share-cursors-between-people-and-computers', 'do-work/rows.py')


_INITIAL_POLICY = load_hands_speed_policy() if DEFAULT_HANDS_SPEED_POLICY_PATH.is_file() else {}
_HANDS_CFG = _INITIAL_POLICY.get("his_hands_win", {})
BUSY_S = float(_HANDS_CFG.get("busy_s", 1.5))
WAIT_POLL_S = float(_HANDS_CFG.get("wait_poll_s", 0.05))


def human_idle_s(state: dict) -> float | None:
    """Seconds since the person last pressed a key or moved the mouse, as the client reported it
    in client.state field `human_idle_s`; None when the client did not report it."""
    v = state.get("human_idle_s")
    if isinstance(v, bool) or not isinstance(v, (int, float)) or v != v or v < 0:
        return None
    return float(v)


async def hands_free(session) -> bool:
    """True when the person has been idle BUSY_S, now or within BUSY_S of waiting.
    False after the wait: the act line must not post. Writes one `pointer.taken` event per refusal.
    A live person's cursor holding an AI cursor (a grab, cursors/fingers.py) is the person's hand on
    the pointer: the act line refuses at once and says so."""
    if _cursor_rows().person_holds_ai_at():
        await session.emit("pointer.taken", holder="person-cursor")
        return False
    idle = human_idle_s(session.state)
    if idle is None or idle >= BUSY_S:
        return True
    await session.emit("pointer.taken", idle_s=round(idle, 3))
    deadline = session.clock.now() + BUSY_S
    while session.clock.now() < deadline:
        await asyncio.sleep(WAIT_POLL_S)
        idle = human_idle_s(session.state)
        if idle is None or idle >= BUSY_S:
            return True
    return False


@dataclass(frozen=True)
class ActionTimingRecord:
    line: str
    path_kind: str
    model_calls: int
    frame_t: float
    decided_t: float
    posted_t: float
    acked_t: float
    action_ms: float
    budget_ms: float
    within_budget: bool
    stale_dropped: bool = False
    hands_yielded: bool = False
    element_id: int | None = None
    reason: str = "ok"

    def to_row(self) -> dict[str, Any]:
        return asdict(self)


def record_action_time(
    action_times: list[dict[str, Any]],
    record: ActionTimingRecord,
    *,
    log_path: str | os.PathLike[str] | None = None,
) -> dict[str, Any]:
    """Append a structured V12 action_times row to an in-memory list and optional JSONL log."""
    row = record.to_row()
    action_times.append(row)
    if log_path is not None:
        p = Path(log_path)
        p.parent.mkdir(parents=True, exist_ok=True)
        with p.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(row, ensure_ascii=False) + "\n")
    return row


def measure_known_click_path(
    text: str,
    table: Any,
    *,
    ax_press_fn: Callable[[Any], bool],
    action_times: list[dict[str, Any]] | None = None,
    log_path: str | os.PathLike[str] | None = None,
    policy: dict[str, Any] | None = None,
) -> ActionTimingRecord:
    """Run and time one V12-3 known-click action with ZERO model calls and log it to ``action_times``."""
    from .known_click import known_ref_press

    cfg = policy if policy is not None else load_hands_speed_policy()
    budgets = cfg.get("latency_budgets_ms", {})
    budget_ms = float(budgets.get("known_click_max_ms", 179.0))

    frame_t = time.perf_counter()
    res = known_ref_press(text, table, ax_press_fn=ax_press_fn)
    decided_t = frame_t + (res.elapsed_ms / 1000.0)
    acked_t = time.perf_counter()
    action_ms = (acked_t - frame_t) * 1000.0
    rec = ActionTimingRecord(
        line=text,
        path_kind="known_click",
        model_calls=0,
        frame_t=frame_t,
        decided_t=decided_t,
        posted_t=decided_t,
        acked_t=acked_t,
        action_ms=round(action_ms, 6),
        budget_ms=budget_ms,
        within_budget=(res.pressed and action_ms <= budget_ms),
        element_id=res.element_id,
        reason=res.reason,
    )
    if action_times is not None or log_path is not None:
        record_action_time(action_times if action_times is not None else [], rec, log_path=log_path)
    return rec


def measure_new_screen_action_model(
    line: str,
    predict_fn: Callable[[str], dict[str, Any]],
    *,
    action_times: list[dict[str, Any]] | None = None,
    log_path: str | os.PathLike[str] | None = None,
    policy: dict[str, Any] | None = None,
) -> ActionTimingRecord:
    """Measure one V12-5 new-screen action-model step against the DATA 274 ms baseline."""
    cfg = policy if policy is not None else load_hands_speed_policy()
    budgets = cfg.get("latency_budgets_ms", {})
    baseline_ms = float(budgets.get("new_screen_action_model_baseline_ms", 274.0))

    frame_t = time.perf_counter()
    pred = predict_fn(line)
    decided_t = time.perf_counter()
    acked_t = time.perf_counter()
    action_ms = (acked_t - frame_t) * 1000.0
    ok = bool(isinstance(pred, dict) and pred.get("ok", True))
    rec = ActionTimingRecord(
        line=line,
        path_kind="new_screen_action_model",
        model_calls=int(pred.get("model_calls", 1)) if isinstance(pred, dict) else 1,
        frame_t=frame_t,
        decided_t=decided_t,
        posted_t=decided_t,
        acked_t=acked_t,
        action_ms=round(action_ms, 6),
        budget_ms=baseline_ms,
        within_budget=(ok and action_ms <= baseline_ms),
        element_id=pred.get("element_id") if isinstance(pred, dict) else None,
        reason=str(pred.get("reason", "ok")) if isinstance(pred, dict) else "ok",
    )
    if action_times is not None or log_path is not None:
        record_action_time(action_times if action_times is not None else [], rec, log_path=log_path)
    return rec


def summarize_action_times(rows: list[dict[str, Any]]) -> dict[str, Any]:
    """Compute p50/p95/p99/max latency and budget compliance from recorded ``action_times`` rows."""
    if not rows:
        return {"count": 0, "within_budget": 0, "p50_ms": 0.0, "p95_ms": 0.0, "p99_ms": 0.0, "max_ms": 0.0}
    vals = sorted(float(r["action_ms"]) for r in rows)
    n = len(vals)

    def _pct(p: float) -> float:
        idx = min(n - 1, max(0, int((p / 100.0) * (n - 1))))
        return round(vals[idx], 6)

    within = sum(1 for r in rows if r.get("within_budget"))
    zero_model = sum(1 for r in rows if int(r.get("model_calls", 0)) == 0)
    return {
        "count": n,
        "within_budget": within,
        "zero_model_calls": zero_model,
        "p50_ms": _pct(50.0),
        "p95_ms": _pct(95.0),
        "p99_ms": _pct(99.0),
        "max_ms": round(vals[-1], 6),
    }
