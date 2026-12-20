"""Accessibility (AX) helpers: read the element under a point, press it.

Reading needs the Accessibility permission. All calls fail soft (return None)
so the agent keeps working from pixels when AX is unavailable.
"""

from __future__ import annotations

from dataclasses import dataclass


@dataclass
class AXElement:
    role: str = ""
    title: str = ""
    description: str = ""
    value: str = ""
    x: float = 0.0
    y: float = 0.0
    w: float = 0.0
    h: float = 0.0
    ref: object = None

    def label(self) -> str:
        name = self.title or self.description or self.value
        name = (name or "").replace("\n", " ")[:60]
        return f"{self.role.removeprefix('AX') or 'element'} {name!r}".strip()


def _attr(AS, elem, name):
    try:
        err, val = AS.AXUIElementCopyAttributeValue(elem, name, None)
    except Exception:
        return None
    return val if err == 0 else None


def _describe(AS, elem) -> AXElement:
    out = AXElement(ref=elem)
    for field, attr in (
        ("role", "AXRole"),
        ("title", "AXTitle"),
        ("description", "AXDescription"),
        ("value", "AXValue"),
    ):
        v = _attr(AS, elem, attr)
        if isinstance(v, (str, int, float)):
            setattr(out, field, str(v))
    pos = _attr(AS, elem, "AXPosition")
    size = _attr(AS, elem, "AXSize")
    try:
        if pos is not None:
            ok, p = AS.AXValueGetValue(pos, AS.kAXValueCGPointType, None)
            if ok:
                out.x, out.y = float(p.x), float(p.y)
        if size is not None:
            ok, s = AS.AXValueGetValue(size, AS.kAXValueCGSizeType, None)
            if ok:
                out.w, out.h = float(s.width), float(s.height)
    except Exception:
        pass
    return out


def element_chain(gx: float, gy: float, depth: int = 4) -> list[AXElement]:
    """The element at a global point plus up to `depth` ancestors."""
    try:
        import ApplicationServices as AS
    except Exception:
        return []
    try:
        system = AS.AXUIElementCreateSystemWide()
        err, elem = AS.AXUIElementCopyElementAtPosition(system, gx, gy, None)
    except Exception:
        return []
    if err != 0 or elem is None:
        return []
    chain = [_describe(AS, elem)]
    cur = elem
    for _ in range(depth):
        cur = _attr(AS, cur, "AXParent")
        if cur is None:
            break
        d = _describe(AS, cur)
        if d.role in {"AXApplication"}:
            break
        chain.append(d)
    return chain


class GlobalCoordinateClickExcludedError(PermissionError):
    """Raised fail-closed when a caller attempts to fall back to global coordinate clicking (V75-C)."""


def press(element: AXElement) -> bool:
    """AXPress the element (live mode only). True on success."""
    try:
        import ApplicationServices as AS

        return AS.AXUIElementPerformAction(element.ref, "AXPress") == 0
    except Exception:
        return False


def press_ref(
    element_or_ref: object,
    *,
    fixture_press=None,
    allow_coordinate_fallback: bool = False,
) -> tuple[bool, str]:
    """V75-C ref-only AXPress: invokes AXPress on a live AX ref and NEVER falls back to global coordinates.

    Returns ``(ok, reason)`` where ``reason`` is ``"ok"``, ``"missing_ref"``, or ``"ax_press_failed"``.
    Raises ``GlobalCoordinateClickExcludedError`` if ``allow_coordinate_fallback=True``.
    """
    if allow_coordinate_fallback:
        raise GlobalCoordinateClickExcludedError(
            "Global coordinate clicks are excluded under the V75-C AX ref-press path."
        )
    if isinstance(element_or_ref, AXElement):
        ref = element_or_ref.ref
    elif isinstance(element_or_ref, dict):
        ref = element_or_ref.get("ref")
    else:
        ref = element_or_ref
    if ref is None:
        return False, "missing_ref"
    if fixture_press is not None:
        ok = bool(fixture_press(ref))
        return (True, "ok") if ok else (False, "ax_press_failed")
    try:
        import ApplicationServices as AS

        ok = AS.AXUIElementPerformAction(ref, "AXPress") == 0
        return (True, "ok") if ok else (False, "ax_press_failed")
    except Exception:
        return False, "ax_press_failed"


def is_trusted() -> bool:
    try:
        import ApplicationServices as AS

        return bool(AS.AXIsProcessTrusted())
    except Exception:
        return False
