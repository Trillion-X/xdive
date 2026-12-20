"""Deterministic VeriSafe-method pre-action check (V76-1, own code).

Runs between Rule 2 (hard deny + always-confirm combos/multiline) and the
decider/fast-path in `SafetyGate.assess`. Checks each proposed act against:
1. The observed accessibility element table (missing/stale element id, disabled
   element, out-of-frame coordinates, coordinate click landing on a risky or
   disabled or secure element, typing into a password/non-editable element).
2. The person's stated constraints (allowed/forbidden apps, read-only mode,
   forbidden verbs, forbidden target names/roles, forbidden text patterns,
   bounding region, max typed text length).

Zero ML or network calls; O(N) over the observed element table. When neither an
element table nor stated constraints are supplied, returns None immediately so
existing callers see zero behaviour change.
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from typing import Any, Mapping, Sequence

from .elements import command_element, element_describe, element_dialog, element_name, element_names
from .local import BACKS_OUT, risky

COORDINATE_VERBS = frozenset({"click", "double", "drag", "move", "scroll"})
MUTATING_COORDINATE_VERBS = frozenset({"click", "double", "drag"})
TEXT_VERBS = frozenset({"type", "el_type"})
ELEMENT_VERBS = frozenset({"el_press", "el_type", "el_focus"})
NON_EDITABLE_ROLES = frozenset(
    {
        "AXButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXLink",
        "AXImage",
        "AXMenuItem",
        "AXMenuButton",
        "AXStaticText",
        "AXTab",
        "AXSlider",
        "button",
        "checkbox",
        "radio",
        "link",
        "image",
    }
)
SAFE_NAV_KEYS = frozenset({"up", "down", "left", "right", "tab", "escape", "pageup", "pagedown", "home", "end"})
READ_ONLY_VERBS = frozenset({"scroll", "move", "wait", "point", "circle", "say", "done"})

_SECRET_PATTERN_HINTS = {
    "password": re.compile(r"(?i)(pass(word|phrase)?|pwd|secret)"),
    "credit card": re.compile(r"\b(?:\d[ -]*?){13,16}\b"),
    "card number": re.compile(r"\b(?:\d[ -]*?){13,16}\b"),
    "ssn": re.compile(r"\b\d{3}-\d{2}-\d{4}\b"),
    "api key": re.compile(r"(?i)(sk-[a-z0-9]{10,}|ghp_[a-z0-9]{10,}|AIza[a-z0-9_-]{10,}|api[_-]?key)"),
    "token": re.compile(r"(?i)(bearer\s+[a-z0-9._-]{10,}|ghp_[a-z0-9]{10,}|sk-[a-z0-9]{10,})"),
}


@dataclass(frozen=True)
class PreActionVerdict:
    """Deterministic pre-action decision returned before the decider runs."""

    action: str  # "confirm" | "deny"
    reason: str
    rule: str


@dataclass(frozen=True)
class ActionConstraints:
    """Person's stated constraints checked deterministically before any act."""

    allowed_apps: tuple[str, ...] = ()
    forbidden_apps: tuple[str, ...] = ()
    forbidden_targets: tuple[str, ...] = ()
    forbidden_verbs: tuple[str, ...] = ()
    forbidden_text_patterns: tuple[str, ...] = ()
    read_only: bool = False
    allow_secure_fields: bool = False
    stay_within_region: tuple[float, float, float, float] | None = None  # (x, y, w, h)
    max_text_length: int | None = None
    stated_lines: tuple[str, ...] = field(default_factory=tuple)

    @classmethod
    def from_input(cls, raw: ActionConstraints | Mapping[str, Any] | Sequence[str] | str | None) -> ActionConstraints | None:
        if raw is None:
            return None
        if isinstance(raw, cls):
            return raw
        if isinstance(raw, str):
            return parse_stated_constraints([raw])
        if isinstance(raw, Mapping):
            base = parse_stated_constraints(raw.get("stated") or raw.get("stated_lines") or ())
            region = raw.get("stay_within_region")
            region_tuple = tuple(float(v) for v in region) if isinstance(region, (list, tuple)) and len(region) == 4 else base.stay_within_region
            max_len = raw.get("max_text_length")
            return cls(
                allowed_apps=_merge_tuple(base.allowed_apps, raw.get("allowed_apps")),
                forbidden_apps=_merge_tuple(base.forbidden_apps, raw.get("forbidden_apps")),
                forbidden_targets=_merge_tuple(base.forbidden_targets, raw.get("forbidden_targets")),
                forbidden_verbs=_merge_tuple(base.forbidden_verbs, raw.get("forbidden_verbs")),
                forbidden_text_patterns=_merge_tuple(base.forbidden_text_patterns, raw.get("forbidden_text_patterns")),
                read_only=bool(raw.get("read_only", base.read_only)),
                allow_secure_fields=bool(raw.get("allow_secure_fields", base.allow_secure_fields)),
                stay_within_region=region_tuple,
                max_text_length=int(max_len) if max_len is not None else base.max_text_length,
                stated_lines=base.stated_lines,
            )
        if isinstance(raw, Sequence):
            return parse_stated_constraints([str(x) for x in raw if str(x).strip()])
        return None


def _merge_tuple(base: tuple[str, ...], extra: Any) -> tuple[str, ...]:
    items = list(base)
    if isinstance(extra, str) and extra.strip():
        items.append(extra.strip())
    elif isinstance(extra, (list, tuple, set, frozenset)):
        for v in extra:
            s = str(v).strip()
            if s and s not in items:
                items.append(s)
    return tuple(items)


def _split_list(text: str) -> list[str]:
    cleaned = re.sub(r"[.;!?]+$", "", text.strip())
    parts = re.split(r"\s*(?:,|/|\bor\b|\band\b)\s*", cleaned, flags=re.I)
    return [p.strip(" '\"") for p in parts if p.strip(" '\"")]


def parse_stated_constraints(lines: Sequence[str] | str) -> ActionConstraints:
    """Parse plain-English stated person constraints into deterministic rules."""
    if isinstance(lines, str):
        lines = [lines]
    allowed_apps: list[str] = []
    forbidden_apps: list[str] = []
    forbidden_targets: list[str] = []
    forbidden_verbs: list[str] = []
    forbidden_text_patterns: list[str] = []
    read_only = False
    stated: list[str] = []

    for raw in lines:
        line = str(raw).strip()
        if not line:
            continue
        stated.append(line)
        low = line.lower()

        if re.search(r"\b(read[- ]?only|do not modify|don't modify|just look|only read|no edits?)\b", low):
            read_only = True

        m_only = re.search(r"\bonly(?:\s+act|\s+work|\s+click|\s+type)?\s+in\s+([a-z0-9._\-\s,/]+)", line, re.I)
        if m_only:
            allowed_apps.extend(_split_list(m_only.group(1)))

        m_forb_app = re.search(
            r"\b(?:do not|don't|never)\s+(?:touch|open|use|act in|switch to)\s+(?:the\s+)?(?:app\s+)?([A-Za-z0-9._\-]+(?:\s+(?:or|and)\s+[A-Za-z0-9._\-]+)*)",
            line,
            re.I,
        )
        if m_forb_app:
            forbidden_apps.extend(_split_list(m_forb_app.group(1)))

        m_forb_target = re.search(
            r"\b(?:do not|don't|never)\s+(?:click|press|hit|submit|trigger|activate)\s+(?:on\s+)?(?:the\s+)?(.+)",
            line,
            re.I,
        )
        if m_forb_target:
            forbidden_targets.extend(_split_list(m_forb_target.group(1)))

        if re.search(r"\b(?:do not|don't|never)\s+type\s*$", low) or re.search(r"\bno typing\b", low):
            forbidden_verbs.extend(["type", "el_type"])

        m_forb_text = re.search(r"\b(?:do not|don't|never)\s+(?:type|enter|paste)\s+(.+)", line, re.I)
        if m_forb_text:
            for item in _split_list(m_forb_text.group(1)):
                if item:
                    forbidden_text_patterns.append(item)

    return ActionConstraints(
        allowed_apps=tuple(dict.fromkeys(allowed_apps)),
        forbidden_apps=tuple(dict.fromkeys(forbidden_apps)),
        forbidden_targets=tuple(dict.fromkeys(forbidden_targets)),
        forbidden_verbs=tuple(dict.fromkeys(v.lower() for v in forbidden_verbs)),
        forbidden_text_patterns=tuple(dict.fromkeys(forbidden_text_patterns)),
        read_only=read_only,
        stated_lines=tuple(stated),
    )


def _normalize_app(name: str) -> str:
    return re.sub(r"[^a-z0-9]+", "", name.strip().lower())


def _app_matches(app: str, spec: str) -> bool:
    a = app.strip().lower()
    s = spec.strip().lower()
    if not a or not s:
        return False
    if s == "*":
        return True
    if a == s:
        return True
    a_tail = a.rsplit(".", 1)[-1]
    s_tail = s.rsplit(".", 1)[-1]
    an, sn = _normalize_app(a), _normalize_app(s)
    atn, stn = _normalize_app(a_tail), _normalize_app(s_tail)
    if an == sn or atn == stn:
        return True
    # macOS bundle id tails like "slackmacgap" matching "slack"
    if "." in a and "." not in s and len(sn) >= 4 and atn.startswith(sn):
        return True
    if "." in s and "." not in a and len(an) >= 4 and stn.startswith(an):
        return True
    return False


def _extract_table(element_table: Any) -> tuple[dict[int, dict[str, Any]], tuple[int, int] | None]:
    """Normalize an ElementTable object, dict[int, dict], or list[dict] into (by_id, frame_size)."""
    if element_table is None:
        return {}, None
    frame_size: tuple[int, int] | None = None
    if hasattr(element_table, "elements") and isinstance(getattr(element_table, "elements"), dict):
        w = getattr(element_table, "width", None)
        h = getattr(element_table, "height", None)
        if isinstance(w, int) and isinstance(h, int) and w > 0 and h > 0:
            frame_size = (w, h)
        return element_table.elements, frame_size
    if isinstance(element_table, Mapping):
        if "elements" in element_table and isinstance(element_table["elements"], (list, dict)):
            frame = element_table.get("frame")
            if isinstance(frame, (list, tuple)) and len(frame) == 2:
                frame_size = (int(frame[0]), int(frame[1]))
            els = element_table["elements"]
            if isinstance(els, dict):
                return {int(k): v for k, v in els.items() if isinstance(v, dict)}, frame_size
            return {int(e.get("n", i + 1)): e for i, e in enumerate(els) if isinstance(e, dict)}, frame_size
        return {int(k): v for k, v in element_table.items() if isinstance(v, dict)}, None
    if isinstance(element_table, Sequence):
        return {int(e.get("n", i + 1)): e for i, e in enumerate(element_table) if isinstance(e, dict)}, None
    return {}, None


def _is_secure_element(el: dict[str, Any]) -> bool:
    role = str(el.get("role") or "")
    subrole = str(el.get("subrole") or "")
    if "secure" in f"{role} {subrole}".lower():
        return True
    names = " ".join(element_names(el)).lower()
    return bool(re.search(r"\b(password|passcode|passphrase|pin code|cvv|security code)\b", names))


def _element_at_point(table: dict[int, dict[str, Any]], x: float, y: float) -> tuple[int, dict[str, Any]] | None:
    """Return the smallest-area observed element whose rect contains (x, y)."""
    best: tuple[float, int, dict[str, Any]] | None = None
    for n, el in table.items():
        ex, ey, ew, eh = el.get("x"), el.get("y"), el.get("w"), el.get("h")
        if not all(isinstance(v, (int, float)) for v in (ex, ey, ew, eh)):
            continue
        if ew <= 0 or eh <= 0:
            continue
        if ex <= x < ex + ew and ey <= y < ey + eh:
            area = float(ew) * float(eh)
            if best is None or area < best[0]:
                best = (area, n, el)
    return (best[1], best[2]) if best is not None else None


def _cmd_point(cmd: Any, el: dict[str, Any] | None) -> tuple[float, float] | None:
    args = getattr(cmd, "args", None) or {}
    if "x" in args and "y" in args and isinstance(args["x"], (int, float)) and isinstance(args["y"], (int, float)):
        return float(args["x"]), float(args["y"])
    if el is not None and all(isinstance(el.get(k), (int, float)) for k in ("x", "y", "w", "h")):
        return float(el["x"]) + float(el["w"]) / 2.0, float(el["y"]) + float(el["h"]) / 2.0
    return None


def _element_is_risky(el: dict[str, Any]) -> str:
    for name in element_names(el):
        if risky(name):
            return f"observed element {element_describe(el)} matches risky action"
    dialog = element_dialog(el)
    if dialog and risky(dialog) and not BACKS_OUT.match(element_name(el)):
        return f"observed element {element_describe(el)} sits in risky dialog {dialog[:80]!r}"
    return ""


def _target_matches_forbidden(el: dict[str, Any] | None, under: str, forbidden: tuple[str, ...]) -> str | None:
    if not forbidden:
        return None
    haystacks: list[str] = []
    if under:
        haystacks.append(under)
    if el is not None:
        haystacks.extend(element_names(el))
        for k in ("ancestor", "dialog", "role", "value"):
            v = el.get(k)
            if isinstance(v, str) and v.strip():
                haystacks.append(v.strip())
    for term in forbidden:
        pat = re.compile(rf"(?i)\b{re.escape(term)}\b")
        for text in haystacks:
            if pat.search(text):
                return term
    return None


def _text_matches_forbidden(text: str, patterns: tuple[str, ...]) -> str | None:
    for pat in patterns:
        low = pat.lower().strip()
        hint = _SECRET_PATTERN_HINTS.get(low)
        if hint is not None and hint.search(text):
            return pat
        if low and low in text.lower():
            return pat
    return None


def pre_action_check(
    cmd: Any,
    *,
    element_table: Any = None,
    constraints: ActionConstraints | Mapping[str, Any] | Sequence[str] | str | None = None,
    app: str | None = None,
    under: str = "",
    targets: Sequence[dict[str, Any]] = (),
) -> PreActionVerdict | None:
    """Deterministic VeriSafe-method pre-action check against observed UI table & stated constraints.

    Returns None when the act satisfies all deterministic pre-action invariants
    (passing control on to the fast path / decider without adding false blocks).
    """
    c = ActionConstraints.from_input(constraints)
    table, frame_size = _extract_table(element_table)
    if c is None and not table and frame_size is None:
        return None

    verb = str(getattr(cmd, "verb", "") or "")
    args = getattr(cmd, "args", None) or {}
    cmd_el = command_element(cmd)
    resolved_el: dict[str, Any] | None = cmd_el or (targets[0] if targets else None)

    # ---------------- 1. Person's stated constraints ----------------
    if c is not None:
        if app:
            for forb in c.forbidden_apps:
                if _app_matches(app, forb):
                    return PreActionVerdict(
                        "deny",
                        f"pre-action constraint: app {app!r} is forbidden ({forb!r})",
                        "constraint.forbidden_app",
                    )
            if c.allowed_apps and not any(_app_matches(app, allowed) for allowed in c.allowed_apps):
                return PreActionVerdict(
                    "deny",
                    f"pre-action constraint: app {app!r} is outside allowed apps ({', '.join(c.allowed_apps)})",
                    "constraint.allowed_apps",
                )

        if c.read_only:
            is_nav_press = verb == "press" and set(args.get("keys") or ()) <= SAFE_NAV_KEYS
            if verb not in READ_ONLY_VERBS and not is_nav_press:
                return PreActionVerdict(
                    "deny",
                    f"pre-action constraint: read-only mode blocks mutating act {verb!r}",
                    "constraint.read_only",
                )

        if verb.lower() in c.forbidden_verbs:
            return PreActionVerdict(
                "deny",
                f"pre-action constraint: verb {verb!r} is forbidden",
                "constraint.forbidden_verb",
            )

        if verb in TEXT_VERBS:
            text = str(args.get("text") or "")
            if c.max_text_length is not None and len(text) > c.max_text_length:
                return PreActionVerdict(
                    "deny",
                    f"pre-action constraint: text length {len(text)} exceeds max {c.max_text_length}",
                    "constraint.max_text_length",
                )
            hit_text = _text_matches_forbidden(text, c.forbidden_text_patterns)
            if hit_text is not None:
                return PreActionVerdict(
                    "deny",
                    f"pre-action constraint: typed text matches forbidden pattern {hit_text!r}",
                    "constraint.forbidden_text",
                )

    # ---------------- 2. Observed element table checks ----------------
    if table or frame_size is not None:
        # E1: Element command referencing an id missing from observed table
        if verb in ELEMENT_VERBS:
            ref_id = args.get("n")
            if ref_id is None and isinstance(cmd_el, dict):
                ref_id = cmd_el.get("n")
            if isinstance(ref_id, int) and table:
                if ref_id not in table:
                    return PreActionVerdict(
                        "confirm",
                        f"pre-action: element #{ref_id} is not in the observed element table",
                        "table.missing_element",
                    )
                resolved_el = table[ref_id]

        # E2: Coordinate bounds + hit-test against observed element table
        if verb in COORDINATE_VERBS and "x" in args and "y" in args:
            px, py = float(args["x"]), float(args["y"])
            if frame_size is not None:
                fw, fh = frame_size
                if not (0 <= px < fw and 0 <= py < fh):
                    return PreActionVerdict(
                        "confirm",
                        f"pre-action: coordinates ({px:.0f}, {py:.0f}) outside observed frame {fw}x{fh}",
                        "table.out_of_bounds",
                    )
            if table and verb in MUTATING_COORDINATE_VERBS:
                hit = _element_at_point(table, px, py)
                if hit is not None:
                    _hit_id, hit_el = hit
                    if resolved_el is None:
                        resolved_el = hit_el
                    if hit_el.get("enabled") is False:
                        return PreActionVerdict(
                            "confirm",
                            f"pre-action: {verb} at ({px:.0f}, {py:.0f}) lands on disabled {element_describe(hit_el)}",
                            "table.disabled_target",
                        )
                    if _is_secure_element(hit_el) and not (c and c.allow_secure_fields):
                        return PreActionVerdict(
                            "confirm",
                            f"pre-action: {verb} lands on secure/password field {element_describe(hit_el)}",
                            "table.secure_field",
                        )
                    risk_why = _element_is_risky(hit_el)
                    if risk_why:
                        return PreActionVerdict(
                            "confirm",
                            f"pre-action: {verb} at ({px:.0f}, {py:.0f}) hits {risk_why}",
                            "table.risky_coord_target",
                        )

        # E3: Disabled element target on el_* commands
        if resolved_el is not None and verb in (ELEMENT_VERBS | MUTATING_COORDINATE_VERBS):
            if resolved_el.get("enabled") is False:
                return PreActionVerdict(
                    "confirm",
                    f"pre-action: target {element_describe(resolved_el)} is disabled",
                    "table.disabled_target",
                )

        # E4: Typing into secure field or non-editable control
        if verb in TEXT_VERBS and resolved_el is not None:
            if _is_secure_element(resolved_el) and not (c and c.allow_secure_fields):
                return PreActionVerdict(
                    "confirm",
                    f"pre-action: refusing unconfirmed type into secure/password field {element_describe(resolved_el)}",
                    "table.secure_field",
                )
            role = str(resolved_el.get("role") or "")
            if role in NON_EDITABLE_ROLES:
                return PreActionVerdict(
                    "confirm",
                    f"pre-action: cannot type into non-editable {element_describe(resolved_el)}",
                    "table.non_editable_target",
                )

    # ---------------- 3. Constraint checks needing resolved element / point ----------------
    if c is not None:
        if c.forbidden_targets:
            forb_hit = _target_matches_forbidden(resolved_el, under, c.forbidden_targets)
            if forb_hit is not None:
                desc = element_describe(resolved_el) if resolved_el is not None else (under or verb)
                return PreActionVerdict(
                    "deny",
                    f"pre-action constraint: target {desc} matches forbidden target {forb_hit!r}",
                    "constraint.forbidden_target",
                )

        if c.stay_within_region is not None:
            pt = _cmd_point(cmd, resolved_el)
            if pt is not None:
                rx, ry, rw, rh = c.stay_within_region
                if not (rx <= pt[0] <= rx + rw and ry <= pt[1] <= ry + rh):
                    return PreActionVerdict(
                        "deny",
                        f"pre-action constraint: point ({pt[0]:.0f}, {pt[1]:.0f}) outside allowed region ({rx:.0f},{ry:.0f},{rw:.0f}x{rh:.0f})",
                        "constraint.region_bounds",
                    )

    return None
