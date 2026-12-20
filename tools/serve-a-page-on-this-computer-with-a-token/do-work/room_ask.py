"""Answer a spoken question about the newest recorded step without calling any model."""

from __future__ import annotations

import re
from datetime import datetime

WHY = re.compile(r"\b(why|reason|because)\b", re.IGNORECASE)


def _clock(at: str) -> str:
    try:
        return datetime.fromisoformat(at).astimezone().strftime("%I:%M:%S %p %Z")
    except ValueError:
        return at


def _find_matching_step(rows: list[dict], step_id: str | None) -> dict | None:
    if not step_id or not rows:
        return None
    wanted = str(step_id).strip()
    if not wanted:
        return None
    for row in reversed(rows):
        if not isinstance(row, dict):
            continue
        for key in ("step_id", "id", "at"):
            val = row.get(key)
            if val is not None and str(val).strip() == wanted:
                return row
    return None


def answer(question: str, rows: list[dict], *, item: dict | None = None) -> dict:
    if isinstance(item, dict):
        item_data = item.get("data") if isinstance(item.get("data"), dict) else {}
        item_step_id = item.get("step_id") or item_data.get("step_id")
        matched = _find_matching_step(rows, item_step_id)
        raw_reason = item.get("reason") or item_data.get("reason") or (matched.get("reason") if matched else None)
        reason = str(raw_reason).strip() if raw_reason else ""
        if reason or matched is not None:
            label = str(item.get("title") or item.get("kind") or item.get("id") or "this item")
            step_at = (matched.get("at") if matched else None) or item.get("created_at") or item.get("updated_at")
            when = _clock(str(step_at)) if step_at else None
            if matched is not None:
                if matched.get("outcome") == "refused":
                    base = f"At {when} I tried {matched.get('step')} for {label}. It was refused: {matched.get('error')}."
                else:
                    base = f"At {when} I placed {label} during {matched.get('step')}."
            elif when:
                base = f"At {when} {item.get('made_by') or 'I'} placed {label}."
            else:
                base = f"{item.get('made_by') or 'I'} placed {label}."
            text = f"{base} Why: {reason.rstrip('.')}." if reason else f"{base} No reason was written with that step."
            raw_pt = matched.get("point") if matched else None
            if raw_pt is None and item.get("x") is not None and item.get("y") is not None:
                point = (item["x"], item["y"])
            else:
                point = None if raw_pt is None else (raw_pt[0], raw_pt[1])
            return dict(
                text=text,
                point=point,
                step_at=step_at,
                item_id=item.get("id"),
                step_id=item_step_id,
                reason=reason or None,
            )

    if not rows:
        if isinstance(item, dict):
            return dict(
                text="No reason was written for this item yet, and no step has run yet today.",
                point=(item["x"], item["y"]) if item.get("x") is not None and item.get("y") is not None else None,
                item_id=item.get("id"),
                step_id=item.get("step_id"),
                reason=None,
            )
        return dict(text="No step has run yet today, so there is no step to tell you about.", point=None)
    last = rows[-1]
    when = _clock(last["at"])
    if last["outcome"] == "refused":
        text = f"At {when} I tried {last['step']}. It was refused: {last['error']}."
    else:
        text = f"At {when} I ran {last['step']}."
    if WHY.search(question or ""):
        text += f" Why: {last['reason'].rstrip('.')}." if last.get("reason") else " No reason was written with that step."
    point = None if last["point"] is None else (last["point"][0], last["point"][1])
    out = dict(text=text, point=point, step_at=last["at"])
    if isinstance(item, dict):
        out["item_id"] = item.get("id")
        out["step_id"] = item.get("step_id")
        out["reason"] = last.get("reason")
    return out


def ask_live_cursor(
    question: str,
    rows: list[dict],
    *,
    cursor=None,
    agent: str | None = None,
    item: dict | None = None,
) -> dict:
    """V44: Answer a spoken question to the agent cursor and glide the cursor onto the step's point."""
    res = answer(question, rows, item=item)
    point = res.get("point")
    last_agent = agent or (rows[-1].get("agent") if rows and isinstance(rows[-1], dict) else None) or "assistant"
    cursor_moved = False
    if cursor is not None and point is not None:
        x, y = float(point[0]), float(point[1])
        if hasattr(cursor, "move"):
            cursor.move(str(last_agent), x, y, res["text"][:80])
            cursor_moved = True
    res["agent"] = str(last_agent)
    res["cursor_moved"] = cursor_moved
    return res
