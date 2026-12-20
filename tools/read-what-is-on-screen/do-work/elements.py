"""Accessibility element tables for structured screen reading.

A client reads a target app's accessibility tree into a numbered table (id, role, name,
value, enabled, rect in frame pixels) and pushes updates when it changes. Elements whose
centre lies outside the frame are dropped so off-screen content never leaks into prompts.
"""

from __future__ import annotations

import asyncio
import json
import os
import time
import unicodedata
from collections.abc import Iterator, Sequence
from contextlib import asynccontextmanager
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

MAX_ELEMENTS = 150
MAX_WIRE_ELEMENTS = 300
MAX_TEXT = 200
PROMPT_VALUE_CHARS = 60
NAME_KEYS = ("title", "label", "placeholder", "help", "id")
TEXT_KEYS = ("title", "label", "placeholder", "id", "value", "help", "ancestor", "dialog")
LAYERS = ("menu", "popover", "sheet", "dialog")
ACTIONABLE = {
    "AXButton",
    "AXCheckBox",
    "AXRadioButton",
    "AXMenuItem",
    "AXMenuButton",
    "AXPopUpButton",
    "AXLink",
    "AXDisclosureTriangle",
    "AXTab",
    "AXTextField",
    "AXTextArea",
    "AXSearchField",
    "AXComboBox",
    "AXCell",
    "AXRow",
    "AXSlider",
    "AXIncrementor",
    "AXColorWell",
}


def quote(text: str) -> str:
    """Double-quoted string with backslash, quote, newline, and tab escapes."""
    s = text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t")
    return f'"{s}"'


def element_name(el: dict) -> str:
    """Visible name: title, label, placeholder, help (tooltip), then id."""
    for k in NAME_KEYS:
        v = el.get(k)
        if isinstance(v, str) and v.strip():
            return v.strip()
    return ""


def element_role(el: dict) -> str:
    """AXButton -> button, AXTextField -> textfield."""
    r = str(el.get("role") or "")
    return (r[2:] if r.startswith("AX") else r).lower() or "element"


def element_describe(el: dict) -> str:
    """Describe an element safely (name capped at 80 chars)."""
    name = element_name(el)
    if name:
        return f"{element_role(el)} {quote(name[:80])}"
    ancestor = el.get("ancestor")
    if isinstance(ancestor, str) and ancestor.strip():
        return f"{element_role(el)} in {quote(ancestor.strip()[:80])}"
    return element_role(el)


def element_names(el: dict) -> list[str]:
    """Every name the element goes by, plus nearest named ancestor when unnamed."""
    out = [v.strip() for k in NAME_KEYS if isinstance(v := el.get(k), str) and v.strip()]
    if not out and isinstance(a := el.get("ancestor"), str) and a.strip():
        out.append(a.strip())
    return out


def element_dialog(el: dict) -> str:
    """Title and text of the dialog, sheet, or alert around the element, or empty string."""
    d = el.get("dialog")
    return d.strip() if isinstance(d, str) else ""


def _printable_chars(text: str) -> Iterator[str]:
    for ch in text:
        if ch.isprintable():
            yield ch
        elif unicodedata.category(ch) != "Cf":
            yield " "


def _clean_text(v: Any) -> str | None:
    """One line of printable text, capped; drops invisible format characters (Cf)."""
    if not isinstance(v, str):
        return None
    if not v.isprintable():
        v = "".join(_printable_chars(v))
    return " ".join(v.split())[:MAX_TEXT] or None


def _int(v: Any) -> int | None:
    return v if type(v) is int and -(2**31) <= v < 2**31 else None


@asynccontextmanager
async def _timeout_ctx(seconds: float):
    timeout_fn = getattr(asyncio, "timeout", None)
    if timeout_fn is not None:
        async with timeout_fn(seconds):
            yield
        return
    # Python 3.10 fallback
    loop = asyncio.get_running_loop()
    task = asyncio.current_task(loop)
    timed_out = False

    def _cancel() -> None:
        nonlocal timed_out
        timed_out = True
        if task is not None:
            task.cancel()

    handle = loop.call_later(seconds, _cancel)
    try:
        yield
    except asyncio.CancelledError:
        if timed_out:
            raise TimeoutError from None
        raise
    finally:
        handle.cancel()


@dataclass(frozen=True)
class FilteredReadResult:
    """V76-18b filtered accessibility read result + saved full-table path."""

    query: str
    lines: list[str]
    matched_ids: list[int]
    total_elements: int
    saved_full_path: Path | None = None

    def format_output(self) -> str:
        header = f"[filtered elements: {len(self.lines)}/{self.total_elements} matched {self.query!r}]"
        body = "\n".join(self.lines)
        footer = f"[full table saved: {self.saved_full_path}]" if self.saved_full_path is not None else ""
        parts = [p for p in (header, body, footer) if p]
        return "\n".join(parts)


@dataclass
class ElementTable:
    table: str
    frame_seq: int
    width: int
    height: int
    elements: dict[int, dict]
    truncated: bool = False
    t: float = field(default_factory=time.monotonic)
    full_elements: dict[int, dict] | None = None

    @property
    def all_elements(self) -> dict[int, dict]:
        """Full untruncated element map when available, else the capped `elements` map."""
        return self.full_elements if self.full_elements is not None else self.elements

    def get(self, n: int) -> dict | None:
        return self.elements.get(n)

    def get_any(self, n: int) -> dict | None:
        return self.all_elements.get(n)

    def __len__(self) -> int:
        return len(self.elements)

    def fits(self, width: int, height: int) -> bool:
        return (self.width, self.height) == (width, height)

    def _format_line(self, n: int, el: dict, space: str = "pixels") -> str:
        cx, cy = el["x"] + el["w"] // 2, el["y"] + el["h"] // 2
        if space == "norm1000":
            cx, cy = round(cx * 1000 / max(1, self.width)), round(cy * 1000 / max(1, self.height))
        name = element_name(el)
        line = f"#{n} {element_role(el)}"
        if name:
            line += " " + quote(name[:PROMPT_VALUE_CHARS])
        value = el.get("value")
        if value and value != name:
            line += " = " + quote(value[:PROMPT_VALUE_CHARS])
        if el.get("enabled") is False:
            line += " (disabled)"
        if el.get("layer"):
            line += f" (in open {el['layer']})"
        return f"{line} @{cx},{cy}"

    def lines(self, space: str = "pixels", limit: int = MAX_ELEMENTS) -> list[str]:
        """Compact prompt lines: `#2 button "Search" @734,144`."""
        return [self._format_line(n, el, space=space) for n, el in list(self.elements.items())[:limit]]

    def save_full_table(self, path: str | Path, *, space: str = "pixels") -> Path:
        """Atomically save the complete untruncated element table (JSON + formatted lines) to `path`."""
        dest = Path(path)
        dest.parent.mkdir(parents=True, exist_ok=True)
        full = self.all_elements
        payload = {
            "table": self.table,
            "frame_seq": self.frame_seq,
            "frame": [self.width, self.height],
            "total_elements": len(full),
            "truncated": self.truncated,
            "lines": [self._format_line(n, el, space=space) for n, el in full.items()],
            "elements": [{"n": n, **el} for n, el in full.items()],
        }
        tmp = dest.with_suffix(dest.suffix + f".{os.getpid()}.tmp")
        tmp.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        tmp.replace(dest)
        return dest

    def filtered_lines(
        self,
        query: str | Sequence[str] | None = None,
        *,
        space: str = "pixels",
        limit: int = MAX_ELEMENTS,
        save_full_to: str | Path | None = None,
    ) -> FilteredReadResult:
        """V76-18b: Filter accessibility elements by substring(s) and save the full table to a file."""
        saved_path = self.save_full_table(save_full_to, space=space) if save_full_to is not None else None
        full = self.all_elements
        if query is None:
            terms: list[str] = []
            query_label = ""
        elif isinstance(query, str):
            terms = [query.strip().lower()] if query.strip() else []
            query_label = query.strip()
        else:
            terms = [str(q).strip().lower() for q in query if str(q).strip()]
            query_label = " | ".join(terms)

        matched_lines: list[str] = []
        matched_ids: list[int] = []
        for n, el in full.items():
            line = self._format_line(n, el, space=space)
            if terms:
                haystack = " ".join(
                    [
                        line,
                        str(el.get("role") or ""),
                        *(str(el.get(k) or "") for k in TEXT_KEYS),
                    ]
                ).lower()
                if not any(term in haystack for term in terms):
                    continue
            matched_ids.append(n)
            matched_lines.append(line)
            if len(matched_lines) >= limit:
                break

        return FilteredReadResult(
            query=query_label,
            lines=matched_lines,
            matched_ids=matched_ids,
            total_elements=len(full),
            saved_full_path=saved_path,
        )

    def state_text(self, limit: int = 40) -> str:
        """Names and values for a decision question."""
        parts = []
        for el in list(self.elements.values())[:limit]:
            name, value = element_name(el), el.get("value")
            if not (name or value):
                continue
            s = f"{element_role(el)} {quote(name[:40])}" if name else element_role(el)
            if value and value != name:
                s += f" = {quote(value[:PROMPT_VALUE_CHARS])}"
            parts.append(s)
        return "; ".join(parts)


def parse_table(data: dict) -> ElementTable:
    """Validate an accessibility element table payload. Raises ValueError when malformed."""
    table, seq, frame, els = data.get("table"), data.get("frame_seq"), data.get("frame"), data.get("elements")
    if not (isinstance(table, str) and 0 < len(table) <= 64 and table.isprintable()):
        raise ValueError("invalid element table id")
    if _int(seq) is None or seq < 0:
        raise ValueError("invalid element table frame_seq")
    if not (isinstance(frame, list) and len(frame) == 2 and all(_int(v) is not None and v > 0 for v in frame)):
        raise ValueError("invalid element table frame size")
    if not isinstance(els, list) or len(els) > MAX_WIRE_ELEMENTS:
        raise ValueError("invalid or oversized element list")
    w, h = frame
    out: dict[int, dict] = {}
    full_out: dict[int, dict] = {}
    seen: set[int] = set()
    for e in els:
        if not isinstance(e, dict):
            raise ValueError("invalid element")
        n, role = _int(e.get("n")), _clean_text(e.get("role"))
        box = [_int(e.get(k)) for k in ("x", "y", "w", "h")]
        if n is None or n < 1 or role is None or None in box or n in seen:
            raise ValueError("invalid element")
        seen.add(n)
        x, y, ew, eh = box
        if ew <= 0 or eh <= 0 or not (0 <= x + ew // 2 < w and 0 <= y + eh // 2 < h):
            continue
        el: dict[str, Any] = {"role": role[:64], "x": x, "y": y, "w": ew, "h": eh}
        for k in TEXT_KEYS:
            v = _clean_text(e.get(k))
            if v:
                el[k] = v
        if e.get("enabled") is False:
            el["enabled"] = False
        if e.get("layer") in LAYERS:
            el["layer"] = e["layer"]
        full_out[n] = el
        if len(out) < MAX_ELEMENTS:
            out[n] = el
    capped = len(full_out) > MAX_ELEMENTS
    return ElementTable(
        table,
        seq,
        w,
        h,
        out,
        truncated=data.get("truncated") is True or capped,
        full_elements=full_out,
    )


def filtered_read(
    table_or_data: ElementTable | dict[str, Any],
    query: str | Sequence[str] | None = None,
    *,
    save_full_to: str | Path | None = None,
    space: str = "pixels",
    limit: int = MAX_ELEMENTS,
) -> FilteredReadResult:
    """Parse (if needed) and run a V76-18b filtered accessibility read while saving the full table."""
    tbl = table_or_data if isinstance(table_or_data, ElementTable) else parse_table(table_or_data)
    return tbl.filtered_lines(query, space=space, limit=limit, save_full_to=save_full_to)


class ElementStore:
    """Holds the newest accessibility element table and lets callers wait for a frame match."""

    def __init__(self) -> None:
        self.latest: ElementTable | None = None
        self._changed = asyncio.Event()
        self._replaced = asyncio.Event()
        self.received = 0

    def put(self, table: ElementTable) -> None:
        self.latest = table
        self.received += 1
        self._changed.set()
        self._replaced.set()

    def receive(self, data: dict) -> None:
        """Accept a full element table or an `unchanged: true` frame_seq advance."""
        if data.get("unchanged") is True:
            t, seq, frame = self.latest, data.get("frame_seq"), data.get("frame")
            if (
                t is not None
                and data.get("table") == t.table
                and _int(seq) is not None
                and frame == [t.width, t.height]
            ):
                t.frame_seq = max(t.frame_seq, seq)
                self.received += 1
                self._changed.set()
            return
        self.put(parse_table(data))

    def clear(self) -> None:
        self.latest = None

    def for_frame(self, width: int, height: int) -> ElementTable | None:
        t = self.latest
        return t if t is not None and t.fits(width, height) else None

    async def next_table(self, previous: ElementTable | None) -> ElementTable:
        """Wait for new contents (`unchanged` updates only advance frame_seq)."""
        while self.latest is None or self.latest is previous:
            self._replaced.clear()
            await self._replaced.wait()
        return self.latest

    async def wait_for(self, seq: int, width: int, height: int, timeout: float = 0.3) -> ElementTable | None:
        """Return newest table for this frame size, waiting boundedly for `frame_seq >= seq`."""
        loop = asyncio.get_running_loop()
        end = loop.time() + timeout
        while True:
            t = self.latest
            if t is not None and t.frame_seq >= seq:
                break
            left = end - loop.time()
            if left <= 0 or self.received == 0:
                break
            self._changed.clear()
            try:
                async with _timeout_ctx(left):
                    await self._changed.wait()
            except TimeoutError:
                break
        return self.for_frame(width, height)
