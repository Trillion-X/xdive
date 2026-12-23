"""Append-only canonical addressed-marks store for Python runtimes and voice/AI tools.

Reads starter styles and tools from ``../starting-marks.json`` and speaks the exact
``MarkOperationRecord``, ``MarkStyleRecord``, and ``MarkToolRecord`` schemas defined in
``../read-data/addressed-marks.ts``.

Invariants:
- Append-only: erase, undo, clear, and move append reference-effect operations
  (``hide_refs``, ``translate_by_ref``) rather than mutating or deleting history.
- DATA-driven: shapes, colors, widths, fonts, and head geometry come from tool/style
  DATA records (zero hardcoded shape enums).
- Zero artificial glow by default (``glow: False`` unless a style explicitly requests it).
- Direct raw text by default (``box: False`` unless explicitly requested).
"""

from __future__ import annotations

import copy
import json
import math
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence

STARTING_MARKS_PATH = Path(__file__).resolve().parent.parent / "starting-marks.json"

# DATA lookup table mapping legacy short shape aliases to canonical starter tool ids.
LEGACY_TOOL_ALIASES: Dict[str, str] = {
    "pen": "tool:draw",
    "freehand": "tool:draw",
    "stroke": "tool:draw",
    "draw": "tool:draw",
    "line": "tool:line",
    "segment": "tool:line",
    "arrow": "tool:arrow",
    "rect": "tool:rectangle",
    "rectangle": "tool:rectangle",
    "box": "tool:rectangle",
    "ellipse": "tool:ellipse",
    "circle": "tool:ellipse",
    "oval": "tool:ellipse",
    "highlight": "tool:highlight",
    "highlighter": "tool:highlight",
    "text": "tool:text",
    "label": "tool:text",
    "erase": "tool:erase",
    "select": "tool:select-move",
    "move": "tool:select-move",
}


def _now_iso() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def _new_id(prefix: str) -> str:
    return f"{prefix}:{uuid.uuid4().hex[:12]}"


def load_starting_marks(path: Path = STARTING_MARKS_PATH) -> Dict[str, Any]:
    with path.open("r", encoding="utf-8") as fh:
        return json.load(fh)


def _normalize_point(raw: Any) -> Optional[Dict[str, Any]]:
    if isinstance(raw, dict):
        vals = raw.get("values")
        if isinstance(vals, (list, tuple)) and len(vals) >= 2:
            nums = [float(v) for v in vals if isinstance(v, (int, float)) and math.isfinite(v)]
            if len(nums) >= 2:
                out: Dict[str, Any] = {"values": nums}
                if "at" in raw:
                    out["at"] = raw["at"]
                if "weight" in raw and isinstance(raw["weight"], (int, float)):
                    out["weight"] = float(raw["weight"])
                if isinstance(raw.get("meta"), dict):
                    out["meta"] = copy.deepcopy(raw["meta"])
                return out
        if "x" in raw and "y" in raw:
            return {"values": [float(raw["x"]), float(raw["y"])]}
        return None
    if isinstance(raw, (list, tuple)) and len(raw) >= 2:
        nums = [float(v) for v in raw if isinstance(v, (int, float)) and math.isfinite(v)]
        if len(nums) >= 2:
            return {"values": nums}
    return None


def map_points_for_tool(
    tool: Optional[Dict[str, Any]],
    points: Sequence[Dict[str, Any]],
) -> List[Dict[str, Any]]:
    """Pure geometry mapper mirroring ``mapPointsForTool`` in ``addressed-marks.ts``."""
    pts = list(points)
    if len(pts) < 2 or not isinstance(tool, dict):
        return pts
    body = tool.get("body") if isinstance(tool.get("body"), dict) else {}
    mapper = body.get("mapper") if isinstance(body.get("mapper"), dict) else tool.get("mapper")
    if not isinstance(mapper, dict):
        return pts
    kind = mapper.get("kind")
    first = pts[0]
    last = pts[-1]
    if kind == "segment":
        return [first, last]
    if kind == "polygon":
        x0, y0 = float(first["values"][0]), float(first["values"][1])
        x1, y1 = float(last["values"][0]), float(last["values"][1])
        if mapper.get("corners") is True:
            return [
                {"values": [x0, y0]},
                {"values": [x1, y0]},
                {"values": [x1, y1]},
                {"values": [x0, y1]},
            ]
        sides = mapper.get("sides")
        if isinstance(sides, (int, float)) and sides >= 3:
            n = int(round(sides))
            cx = (x0 + x1) / 2.0
            cy = (y0 + y1) / 2.0
            rx = abs(x1 - x0) / 2.0
            ry = abs(y1 - y0) / 2.0
            out: List[Dict[str, Any]] = []
            for idx in range(n):
                angle = (idx / n) * math.tau - math.pi / 2.0
                out.append({"values": [cx + rx * math.cos(angle), cy + ry * math.sin(angle)]})
            return out
    return pts


def tool_emits_closed_set(tool: Optional[Dict[str, Any]]) -> bool:
    if not isinstance(tool, dict):
        return False
    body = tool.get("body") if isinstance(tool.get("body"), dict) else {}
    cset = body.get("coordinate_set") or body.get("coordinateSet") or {}
    if isinstance(cset, dict) and cset.get("closed") is True:
        return True
    mapper = body.get("mapper") or tool.get("mapper") or {}
    return isinstance(mapper, dict) and mapper.get("closed") is True


def tool_head_spec(tool: Optional[Dict[str, Any]]) -> Optional[Dict[str, Any]]:
    if not isinstance(tool, dict):
        return None
    body = tool.get("body") if isinstance(tool.get("body"), dict) else {}
    mapper = body.get("mapper") or tool.get("mapper") or {}
    head = mapper.get("head") if isinstance(mapper, dict) else None
    if not isinstance(head, dict):
        return None
    return {
        "kind": str(head.get("kind") or "chevron"),
        "length": float(head.get("length", 14)),
        "angle_deg": float(head.get("angle_deg", head.get("angleDeg", 28))),
    }


def _merge_style(base: Optional[Dict[str, Any]], local: Any) -> Optional[Dict[str, Any]]:
    if not isinstance(local, dict):
        return copy.deepcopy(base) if base else None
    merged = copy.deepcopy(base) if base else {}
    for key in (
        "id",
        "label",
        "stroke",
        "stroke_token",
        "stroke_width",
        "stroke_opacity",
        "fill",
        "fill_opacity",
        "glow",
        "font_family",
        "font_size",
        "text_box",
    ):
        if key in local and local[key] is not None:
            merged[key] = local[key]
    merged.setdefault("glow", False)
    return merged


def legacy_mark_to_operation(
    legacy: Dict[str, Any],
    *,
    target: Optional[Dict[str, Any]] = None,
    sequence: Optional[int] = None,
    tools: Optional[Sequence[Dict[str, Any]]] = None,
) -> Dict[str, Any]:
    """Convert a legacy ``{shape, points, text, font, size, color, by, layer}`` payload
    into a canonical ``MarkOperationRecord`` dict.

    Zero hardcoded shape switch: resolves ``shape`` via DATA tools (``starting-marks.json``
    plus any custom tools supplied).
    """
    available_tools = list(tools) if tools is not None else list(load_starting_marks().get("tools", []))
    tools_by_id = {str(t.get("id")): t for t in available_tools if isinstance(t, dict) and t.get("id")}

    raw_shape = str(legacy.get("tool_ref") or legacy.get("shape") or ("text" if legacy.get("text") else "pen")).strip()
    tool_id = raw_shape if raw_shape in tools_by_id else LEGACY_TOOL_ALIASES.get(raw_shape.lower(), raw_shape)
    tool_row = tools_by_id.get(tool_id)

    # Support dynamic N-gon aliases like "6-gon", "hexagon", or explicit sides field in DATA form.
    if tool_row is None and isinstance(legacy.get("sides"), (int, float)) and legacy["sides"] >= 3:
        sides = int(round(legacy["sides"]))
        tool_id = f"tool:custom:{sides}gon"
        tool_row = {
            "id": tool_id,
            "label": f"{sides}-gon",
            "body": {
                "coordinate_set": {"closed": True},
                "mapper": {"kind": "polygon", "sides": sides, "closed": True, "inscribed": True},
            },
        }

    op_target = copy.deepcopy(target or legacy.get("target") or {"address": "screen:primary"})
    if isinstance(op_target, str):
        op_target = {"address": op_target}

    made_by = legacy.get("made_by") or legacy.get("madeBy") or legacy.get("by")
    layer_path = legacy.get("layer_path") or legacy.get("layerPath") or legacy.get("layer")

    # Gather raw points from either `points`, `(x,y)-(x2,y2)`, `(x,y,width,height)`, or `(x,y,radius)`.
    raw_points: List[Dict[str, Any]] = []
    if isinstance(legacy.get("points"), list):
        for pt in legacy["points"]:
            norm = _normalize_point(pt)
            if norm is not None:
                raw_points.append(norm)
    elif "x" in legacy and "y" in legacy:
        x0, y0 = float(legacy["x"]), float(legacy["y"])
        if "x2" in legacy and "y2" in legacy:
            raw_points = [{"values": [x0, y0]}, {"values": [float(legacy["x2"]), float(legacy["y2"])]}]
        elif "width" in legacy and "height" in legacy:
            raw_points = [
                {"values": [x0, y0]},
                {"values": [x0 + float(legacy["width"]), y0 + float(legacy["height"])]},
            ]
        elif "radius" in legacy:
            r = float(legacy["radius"])
            raw_points = [{"values": [x0 - r, y0 - r]}, {"values": [x0 + r, y0 + r]}]
        else:
            raw_points = [{"values": [x0, y0]}]

    body: Dict[str, Any] = {"coordinate_sets": [], "effects": {}}
    local_style: Dict[str, Any] = {}
    if legacy.get("color"):
        local_style["stroke"] = str(legacy["color"])
    if legacy.get("stroke"):
        local_style["stroke"] = str(legacy["stroke"])
    if legacy.get("stroke_width") is not None:
        local_style["stroke_width"] = float(legacy["stroke_width"])
    elif legacy.get("line_width") is not None:
        local_style["stroke_width"] = float(legacy["line_width"])
    if legacy.get("opacity") is not None:
        local_style["stroke_opacity"] = float(legacy["opacity"])
    if legacy.get("fill") is not None:
        local_style["fill"] = str(legacy["fill"])
    if legacy.get("glow") is True:
        local_style["glow"] = True
    else:
        local_style["glow"] = False

    mode = None
    if isinstance(tool_row, dict):
        t_body = tool_row.get("body") if isinstance(tool_row.get("body"), dict) else {}
        mode = t_body.get("mode") or tool_row.get("mode")

    if mode == "text" or (legacy.get("text") and not raw_points[1:]):
        text_val = str(legacy.get("text") or legacy.get("content") or "")
        anchor = raw_points[0] if raw_points else {"values": [0.0, 0.0]}
        text_payload: Dict[str, Any] = {
            "content": text_val,
            "font_family": str(legacy.get("font_family") or legacy.get("font") or "system-ui"),
            "font_size": float(legacy.get("font_size") or legacy.get("size") or 28),
            "box": bool(legacy.get("box", False)),
        }
        if legacy.get("font_weight") is not None:
            text_payload["font_weight"] = legacy["font_weight"]
        if legacy.get("align"):
            text_payload["align"] = str(legacy["align"])
        body["text"] = text_payload
        body["coordinate_sets"] = [
            {
                "id": "text:0",
                "closed": False,
                "points": [anchor],
                "text": text_payload,
            }
        ]
    elif raw_points:
        mapped = map_points_for_tool(tool_row, raw_points)
        cset: Dict[str, Any] = {
            "id": "path:0",
            "closed": tool_emits_closed_set(tool_row),
            "points": mapped,
        }
        head = tool_head_spec(tool_row)
        if head:
            cset["head"] = head
        body["coordinate_sets"] = [cset]

    if local_style:
        body["style"] = local_style

    style_ref = legacy.get("style_ref")
    if not style_ref and isinstance(tool_row, dict):
        t_body = tool_row.get("body") if isinstance(tool_row.get("body"), dict) else {}
        style_ref = t_body.get("default_style_ref") or "style:primary-line"

    op: Dict[str, Any] = {
        "id": str(legacy.get("id") or _new_id("mark")),
        "target": op_target,
        "tool_ref": tool_id,
        "style_ref": style_ref or "style:primary-line",
        "created_at": str(legacy.get("created_at") or _now_iso()),
        "body": body,
    }
    if sequence is not None:
        op["sequence"] = int(sequence)
    if made_by:
        op["made_by"] = str(made_by)
    if layer_path:
        op["layer_path"] = str(layer_path)
    if isinstance(legacy.get("media_anchor"), dict):
        op["media_anchor"] = copy.deepcopy(legacy["media_anchor"])
    elif legacy.get("media_ref") is not None and legacy.get("time_ms") is not None:
        op["media_anchor"] = {
            "media_ref": str(legacy["media_ref"]),
            "time_ms": float(legacy["time_ms"]),
            "duration_ms": float(legacy.get("duration_ms", 3000.0)),
        }
    if isinstance(legacy.get("window_anchor"), dict):
        op["window_anchor"] = copy.deepcopy(legacy["window_anchor"])
    return op


class AddressedMarksStore:
    """Append-only store for canonical addressed-marks records (operations, styles, tools)."""

    def __init__(
        self,
        store_dir: Optional[Path | str] = None,
        *,
        starting_marks_path: Path = STARTING_MARKS_PATH,
    ) -> None:
        self.store_dir = Path(store_dir) if store_dir is not None else None
        self._starting = load_starting_marks(starting_marks_path)
        self._operations: List[Dict[str, Any]] = []
        self._custom_styles: List[Dict[str, Any]] = []
        self._custom_tools: List[Dict[str, Any]] = []
        self._sequence = 0

        if self.store_dir is not None:
            self.store_dir.mkdir(parents=True, exist_ok=True)
            self._load_existing()

    def _jsonl_path(self, name: str) -> Optional[Path]:
        if self.store_dir is None:
            return None
        return self.store_dir / f"{name}.jsonl"

    def _append_jsonl(self, name: str, record: Dict[str, Any]) -> None:
        path = self._jsonl_path(name)
        if path is None:
            return
        with path.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(record, separators=(",", ":"), ensure_ascii=False) + "\n")

    def _load_jsonl(self, name: str) -> List[Dict[str, Any]]:
        path = self._jsonl_path(name)
        if path is None or not path.exists():
            return []
        rows: List[Dict[str, Any]] = []
        with path.open("r", encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                try:
                    parsed = json.loads(line)
                    if isinstance(parsed, dict):
                        rows.append(parsed)
                except json.JSONDecodeError:
                    continue
        return rows

    def _load_existing(self) -> None:
        self._operations = self._load_jsonl("operations")
        self._custom_styles = self._load_jsonl("styles")
        self._custom_tools = self._load_jsonl("tools")
        for op in self._operations:
            seq = op.get("sequence")
            if isinstance(seq, int) and seq > self._sequence:
                self._sequence = seq
        if self._sequence < len(self._operations):
            self._sequence = len(self._operations)

    def list_styles(self) -> List[Dict[str, Any]]:
        by_id: Dict[str, Dict[str, Any]] = {}
        for row in self._starting.get("styles", []):
            if isinstance(row, dict) and row.get("id"):
                by_id[str(row["id"])] = copy.deepcopy(row)
        for row in self._custom_styles:
            if isinstance(row, dict) and row.get("id"):
                by_id[str(row["id"])] = copy.deepcopy(row)
        return sorted(by_id.values(), key=lambda r: (r.get("order", 10**9), str(r.get("id", ""))))

    def list_tools(self) -> List[Dict[str, Any]]:
        by_id: Dict[str, Dict[str, Any]] = {}
        for row in self._starting.get("tools", []):
            if isinstance(row, dict) and row.get("id"):
                by_id[str(row["id"])] = copy.deepcopy(row)
        for row in self._custom_tools:
            if isinstance(row, dict) and row.get("id"):
                by_id[str(row["id"])] = copy.deepcopy(row)
        return sorted(by_id.values(), key=lambda r: (r.get("order", 10**9), str(r.get("id", ""))))

    def list_operations(self) -> List[Dict[str, Any]]:
        return copy.deepcopy(self._operations)

    def record_style(self, style: Dict[str, Any]) -> Dict[str, Any]:
        row = copy.deepcopy(style)
        if not row.get("id"):
            row["id"] = _new_id("style:custom")
        row.setdefault("glow", False)
        row.setdefault("order", 100)
        self._custom_styles.append(row)
        self._append_jsonl("styles", row)
        return copy.deepcopy(row)

    def record_tool(self, tool: Dict[str, Any]) -> Dict[str, Any]:
        row = copy.deepcopy(tool)
        if not row.get("id"):
            row["id"] = _new_id("tool:custom")
        row.setdefault("order", 50)
        self._custom_tools.append(row)
        self._append_jsonl("tools", row)
        return copy.deepcopy(row)

    def append_operation(self, operation: Dict[str, Any]) -> Dict[str, Any]:
        op = copy.deepcopy(operation)
        self._sequence += 1
        op.setdefault("id", _new_id("mark"))
        op.setdefault("target", {"address": "screen:primary"})
        op.setdefault("created_at", _now_iso())
        op["sequence"] = self._sequence
        op.setdefault("body", {"coordinate_sets": [], "effects": {}})
        self._operations.append(op)
        self._append_jsonl("operations", op)
        return copy.deepcopy(op)

    def append_legacy_mark(
        self,
        legacy: Dict[str, Any],
        *,
        target: Optional[Dict[str, Any]] = None,
    ) -> Dict[str, Any]:
        op = legacy_mark_to_operation(legacy, target=target, tools=self.list_tools())
        return self.append_operation(op)

    def materialize(
        self,
        *,
        target_address: Optional[str] = None,
        layer_path: Optional[str] = None,
        media_ref: Optional[str] = None,
        media_time_ms: Optional[float] = None,
        only_media_pinned: bool = False,
    ) -> Dict[str, Any]:
        styles_by_id = {str(s["id"]): s for s in self.list_styles()}
        paths_by_ref: Dict[str, Dict[str, Any]] = {}
        hidden_refs: set[str] = set()

        ordered = sorted(
            self._operations,
            key=lambda o: (o.get("sequence", 10**9), str(o.get("created_at", "")), str(o.get("id", ""))),
        )
        for op in ordered:
            op_target = op.get("target") if isinstance(op.get("target"), dict) else {"address": "target"}
            addr = str(op_target.get("address") or "target")
            if target_address is not None and addr != target_address:
                continue
            op_layer = op.get("layer_path") or op.get("layerPath")
            if layer_path is not None and op_layer != layer_path:
                continue

            body = op.get("body") if isinstance(op.get("body"), dict) else {}
            csets = body.get("coordinate_sets") or body.get("coordinateSets") or []
            if isinstance(csets, dict):
                csets = [csets]
            style_ref = op.get("style_ref") or op.get("styleRef")
            base_style = styles_by_id.get(str(style_ref)) if style_ref else None
            resolved_style = _merge_style(base_style, body.get("style"))

            for idx, cset in enumerate(csets):
                if not isinstance(cset, dict):
                    continue
                pts = [p for p in (_normalize_point(raw) for raw in cset.get("points", [])) if p is not None]
                if not pts:
                    continue
                refs = cset.get("refs")
                ref = str(refs[0]) if isinstance(refs, list) and refs else f"{op['id']}:set:{idx}"
                entry: Dict[str, Any] = {
                    "ref": ref,
                    "operation_id": op["id"],
                    "target": op_target,
                    "tool_ref": op.get("tool_ref"),
                    "style_ref": style_ref,
                    "made_by": op.get("made_by"),
                    "layer_path": op_layer,
                    "created_at": op.get("created_at"),
                    "order": cset.get("order")
                    if isinstance(cset.get("order"), (int, float))
                    else op.get("sequence", idx),
                    "closed": bool(cset.get("closed", False)),
                    "points": pts,
                    "style": resolved_style,
                    "locked": False,
                    "locked_by": None,
                    "rotation_deg": 0.0,
                    "crop": None,
                    "window_anchor": copy.deepcopy(op.get("window_anchor"))
                    if isinstance(op.get("window_anchor"), dict)
                    else None,
                    "media_anchor": copy.deepcopy(op.get("media_anchor"))
                    if isinstance(op.get("media_anchor"), dict)
                    else None,
                }
                head = cset.get("head") or body.get("head")
                if isinstance(head, dict):
                    entry["head"] = copy.deepcopy(head)
                txt = cset.get("text") or body.get("text")
                if isinstance(txt, dict):
                    entry["text"] = copy.deepcopy(txt)
                paths_by_ref[ref] = entry
                hidden_refs.discard(ref)

            effects = body.get("effects") if isinstance(body.get("effects"), dict) else {}
            for ref in effects.get("hide_refs") or effects.get("hideRefs") or []:
                if isinstance(ref, str) and ref:
                    hidden_refs.add(ref)
            for ref in effects.get("show_refs") or effects.get("showRefs") or []:
                if isinstance(ref, str) and ref:
                    hidden_refs.discard(ref)
            lock_by_ref = effects.get("lock_by_ref") or effects.get("lockByRef") or {}
            if isinstance(lock_by_ref, dict):
                for ref, spec in lock_by_ref.items():
                    if ref in paths_by_ref and isinstance(spec, dict):
                        is_locked = bool(spec.get("locked", False))
                        paths_by_ref[ref]["locked"] = is_locked
                        paths_by_ref[ref]["locked_by"] = (
                            str(spec.get("owner") or paths_by_ref[ref].get("made_by") or "") if is_locked else None
                        )
            style_by_ref = effects.get("style_ref_by_ref") or effects.get("styleRefByRef") or {}
            if isinstance(style_by_ref, dict):
                for ref, sref in style_by_ref.items():
                    if ref in paths_by_ref and isinstance(sref, str):
                        paths_by_ref[ref]["style_ref"] = sref
                        if sref in styles_by_id:
                            paths_by_ref[ref]["style"] = copy.deepcopy(styles_by_id[sref])
                        if op.get("made_by"):
                            paths_by_ref[ref]["last_acted_by"] = op.get("made_by")
            order_by_ref = effects.get("order_by_ref") or effects.get("orderByRef") or {}
            if isinstance(order_by_ref, dict):
                for ref, new_order in order_by_ref.items():
                    if ref in paths_by_ref and isinstance(new_order, (int, float)):
                        paths_by_ref[ref]["order"] = new_order
            translate_by_ref = (
                effects.get("translate_by_ref")
                or effects.get("translateByRef")
                or effects.get("move_by_ref")
                or effects.get("moveByRef")
                or {}
            )
            if isinstance(translate_by_ref, dict):
                for ref, delta in translate_by_ref.items():
                    if ref not in paths_by_ref:
                        continue
                    if isinstance(delta, (list, tuple)) and len(delta) >= 2:
                        dx, dy = float(delta[0]), float(delta[1])
                    elif isinstance(delta, dict):
                        dx = float(delta.get("dx", delta.get("x", 0.0)))
                        dy = float(delta.get("dy", delta.get("y", 0.0)))
                    else:
                        continue
                    for pt in paths_by_ref[ref]["points"]:
                        pt["values"][0] += dx
                        pt["values"][1] += dy
                    if op.get("made_by"):
                        paths_by_ref[ref]["last_acted_by"] = op.get("made_by")
                    if effects.get("input_modality"):
                        paths_by_ref[ref]["last_input_modality"] = str(effects["input_modality"])
            transform_by_ref = effects.get("transform_by_ref") or effects.get("transformByRef") or {}
            if isinstance(transform_by_ref, dict):
                for ref, tspec in transform_by_ref.items():
                    if ref not in paths_by_ref or not isinstance(tspec, dict):
                        continue
                    pts = paths_by_ref[ref]["points"]
                    if not pts:
                        continue
                    sx = float(tspec.get("scale_x", tspec.get("scale", 1.0)))
                    sy = float(tspec.get("scale_y", tspec.get("scale", 1.0)))
                    rot_deg = float(tspec.get("rotation_deg", 0.0))
                    origin = tspec.get("origin")
                    if isinstance(origin, (list, tuple)) and len(origin) >= 2:
                        ox, oy = float(origin[0]), float(origin[1])
                    else:
                        ox = sum(p["values"][0] for p in pts) / len(pts)
                        oy = sum(p["values"][1] for p in pts) / len(pts)
                    rad = math.radians(rot_deg)
                    cos_a = math.cos(rad)
                    sin_a = math.sin(rad)
                    for pt in pts:
                        lx = (pt["values"][0] - ox) * sx
                        ly = (pt["values"][1] - oy) * sy
                        rx = lx * cos_a - ly * sin_a
                        ry = lx * sin_a + ly * cos_a
                        pt["values"][0] = round(ox + rx, 4)
                        pt["values"][1] = round(oy + ry, 4)
                    paths_by_ref[ref]["rotation_deg"] = (
                        float(paths_by_ref[ref].get("rotation_deg", 0.0)) + rot_deg
                    ) % 360.0
                    if op.get("made_by"):
                        paths_by_ref[ref]["last_acted_by"] = op.get("made_by")
            crop_by_ref = effects.get("crop_by_ref") or effects.get("cropByRef") or {}
            if isinstance(crop_by_ref, dict):
                for ref, cspec in crop_by_ref.items():
                    if ref not in paths_by_ref:
                        continue
                    if cspec is None:
                        paths_by_ref[ref]["crop"] = None
                    elif isinstance(cspec, dict):
                        paths_by_ref[ref]["crop"] = {
                            "x": float(cspec.get("x", 0.0)),
                            "y": float(cspec.get("y", 0.0)),
                            "width": max(0.0, float(cspec.get("width", 1.0))),
                            "height": max(0.0, float(cspec.get("height", 1.0))),
                            "unit": str(cspec.get("unit", "px")),
                        }
                    if op.get("made_by"):
                        paths_by_ref[ref]["last_acted_by"] = op.get("made_by")
            window_anchor_by_ref = effects.get("window_anchor_by_ref") or effects.get("windowAnchorByRef") or {}
            if isinstance(window_anchor_by_ref, dict):
                for ref, wspec in window_anchor_by_ref.items():
                    if ref in paths_by_ref:
                        paths_by_ref[ref]["window_anchor"] = copy.deepcopy(wspec) if isinstance(wspec, dict) else None
            media_anchor_by_ref = effects.get("media_anchor_by_ref") or effects.get("mediaAnchorByRef") or {}
            if isinstance(media_anchor_by_ref, dict):
                for ref, mspec in media_anchor_by_ref.items():
                    if ref in paths_by_ref:
                        paths_by_ref[ref]["media_anchor"] = copy.deepcopy(mspec) if isinstance(mspec, dict) else None

        visible: List[Dict[str, Any]] = []
        for ref, p in paths_by_ref.items():
            if ref in hidden_refs:
                continue
            m_anchor = p.get("media_anchor")
            if media_ref is not None:
                if isinstance(m_anchor, dict):
                    if str(m_anchor.get("media_ref") or "") != str(media_ref):
                        if only_media_pinned:
                            continue
                    elif media_time_ms is not None:
                        start = float(m_anchor.get("time_ms", 0.0))
                        dur = max(0.0, float(m_anchor.get("duration_ms", 3000.0)))
                        t = float(media_time_ms)
                        if t < start or t > start + dur:
                            continue
                elif only_media_pinned:
                    continue
            visible.append(p)

        visible.sort(key=lambda p: (p["order"], p["ref"]))
        return {
            "target_address": target_address,
            "layer_path": layer_path,
            "paths": visible,
            "hidden_refs": sorted(hidden_refs),
            "operations_count": len(self._operations),
        }

    def _find_mark(self, ref: str) -> Optional[Dict[str, Any]]:
        mat = self.materialize()
        for p in mat["paths"]:
            if p["ref"] == ref:
                return p
        return None

    def _assert_mark_mutable(self, ref: str, actor: Optional[str], *, allow_system: bool = False) -> Dict[str, Any]:
        entry = self._find_mark(ref)
        if entry is None:
            raise KeyError(f"Unknown visible mark ref: {ref}")
        if entry.get("locked"):
            owner = str(entry.get("locked_by") or entry.get("made_by") or "").strip()
            acting = str(actor or "").strip()
            if allow_system and acting == "actor:system":
                return entry
            if not acting or (owner and acting != owner):
                raise PermissionError(f"Mark {ref} is locked by its maker {owner!r}; actor {acting!r} cannot modify it")
        return entry

    def lock_mark(
        self,
        ref: str,
        *,
        made_by: str,
        target: Optional[Dict[str, Any]] = None,
        layer_path: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Lock a mark so only its maker can modify or unlock it (`ledger:item:046`)."""
        entry = self._find_mark(ref)
        if entry is None:
            raise KeyError(f"Unknown visible mark ref: {ref}")
        owner = str(entry.get("made_by") or "").strip()
        acting = str(made_by or "").strip()
        if owner and acting != owner:
            raise PermissionError(f"Only maker {owner!r} can lock mark {ref}, not {acting!r}")
        return self.append_operation(
            {
                "id": _new_id("mark:lock"),
                "target": target or entry["target"],
                "tool_ref": "tool:select-move",
                "made_by": acting or owner,
                "layer_path": layer_path or entry.get("layer_path"),
                "body": {
                    "coordinate_sets": [],
                    "effects": {"lock_by_ref": {ref: {"locked": True, "owner": owner or acting}}},
                },
            }
        )

    def unlock_mark(
        self,
        ref: str,
        *,
        made_by: str,
        target: Optional[Dict[str, Any]] = None,
        layer_path: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Unlock a mark; refused unless requested by its maker (`ledger:item:046`)."""
        entry = self._assert_mark_mutable(ref, made_by)
        owner = str(entry.get("locked_by") or entry.get("made_by") or "").strip()
        return self.append_operation(
            {
                "id": _new_id("mark:unlock"),
                "target": target or entry["target"],
                "tool_ref": "tool:select-move",
                "made_by": str(made_by or owner),
                "layer_path": layer_path or entry.get("layer_path"),
                "body": {
                    "coordinate_sets": [],
                    "effects": {"lock_by_ref": {ref: {"locked": False, "owner": owner}}},
                },
            }
        )

    def transform_mark(
        self,
        ref: str,
        *,
        scale_x: float = 1.0,
        scale_y: float = 1.0,
        rotation_deg: float = 0.0,
        origin: Optional[Sequence[float]] = None,
        crop: Optional[Dict[str, Any]] = None,
        clear_crop: bool = False,
        target: Optional[Dict[str, Any]] = None,
        made_by: Optional[str] = None,
        layer_path: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Append-only resize/rotate/crop on a mark (`ledger:item:043`)."""
        entry = self._assert_mark_mutable(ref, made_by)
        effects: Dict[str, Any] = {}
        if scale_x != 1.0 or scale_y != 1.0 or rotation_deg != 0.0:
            tspec: Dict[str, Any] = {
                "scale_x": float(scale_x),
                "scale_y": float(scale_y),
                "rotation_deg": float(rotation_deg),
            }
            if origin is not None and len(origin) >= 2:
                tspec["origin"] = [float(origin[0]), float(origin[1])]
            effects["transform_by_ref"] = {ref: tspec}
        if clear_crop:
            effects["crop_by_ref"] = {ref: None}
        elif isinstance(crop, dict):
            effects["crop_by_ref"] = {ref: copy.deepcopy(crop)}
        return self.append_operation(
            {
                "id": _new_id("mark:transform"),
                "target": target or entry["target"],
                "tool_ref": "tool:select-move",
                "made_by": made_by,
                "layer_path": layer_path or entry.get("layer_path"),
                "body": {
                    "coordinate_sets": [],
                    "effects": effects,
                },
            }
        )

    def pin_mark_to_window(
        self,
        ref: str,
        window_id: str,
        window_frame: Dict[str, Any],
        *,
        made_by: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Pin a mark to a window so it follows live window moves (`ledger:item:047`)."""
        entry = self._assert_mark_mutable(ref, made_by)
        wf = {
            "x": float(window_frame.get("x", 0.0)),
            "y": float(window_frame.get("y", 0.0)),
            "width": max(1.0, float(window_frame.get("width", 1.0))),
            "height": max(1.0, float(window_frame.get("height", 1.0))),
        }
        anchor = {"window_id": str(window_id), "window_frame": wf}
        return self.append_operation(
            {
                "id": _new_id("mark:pin-window"),
                "target": entry["target"],
                "tool_ref": "tool:select-move",
                "made_by": made_by or entry.get("made_by"),
                "layer_path": entry.get("layer_path"),
                "body": {
                    "coordinate_sets": [],
                    "effects": {"window_anchor_by_ref": {ref: anchor}},
                },
            }
        )

    def sync_window_bounds(
        self,
        window_id: str,
        new_frame: Dict[str, Any],
        *,
        scroll_dx: float = 0.0,
        scroll_dy: float = 0.0,
        made_by: str = "actor:system",
    ) -> List[Dict[str, Any]]:
        """Translate all marks pinned to ``window_id`` when the window moves or scrolls (`ledger:item:047`)."""
        nx = float(new_frame.get("x", 0.0))
        ny = float(new_frame.get("y", 0.0))
        nw = max(1.0, float(new_frame.get("width", 1.0)))
        nh = max(1.0, float(new_frame.get("height", 1.0)))
        mat = self.materialize()
        emitted: List[Dict[str, Any]] = []
        for p in mat["paths"]:
            anchor = p.get("window_anchor")
            if not isinstance(anchor, dict) or str(anchor.get("window_id") or "") != str(window_id):
                continue
            old_wf = anchor.get("window_frame") if isinstance(anchor.get("window_frame"), dict) else {}
            dx = (nx - float(old_wf.get("x", nx))) - float(scroll_dx)
            dy = (ny - float(old_wf.get("y", ny))) - float(scroll_dy)
            next_anchor = {"window_id": str(window_id), "window_frame": {"x": nx, "y": ny, "width": nw, "height": nh}}
            op = self.append_operation(
                {
                    "id": _new_id("mark:win-sync"),
                    "target": p["target"],
                    "tool_ref": "tool:select-move",
                    "made_by": made_by,
                    "layer_path": p.get("layer_path"),
                    "body": {
                        "coordinate_sets": [],
                        "effects": {
                            "translate_by_ref": {p["ref"]: [dx, dy]},
                            "window_anchor_by_ref": {p["ref"]: next_anchor},
                        },
                    },
                }
            )
            emitted.append(op)
        return emitted

    def pin_mark_to_media_moment(
        self,
        ref: str,
        media_ref: str,
        time_ms: float,
        duration_ms: float = 3000.0,
        *,
        made_by: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Pin a mark to a specific timestamp in a video or audio file (`ledger:item:048`)."""
        entry = self._assert_mark_mutable(ref, made_by)
        anchor = {
            "media_ref": str(media_ref),
            "time_ms": max(0.0, float(time_ms)),
            "duration_ms": max(0.0, float(duration_ms)),
        }
        return self.append_operation(
            {
                "id": _new_id("mark:pin-media"),
                "target": entry["target"],
                "tool_ref": "tool:select-move",
                "made_by": made_by or entry.get("made_by"),
                "layer_path": entry.get("layer_path"),
                "body": {
                    "coordinate_sets": [],
                    "effects": {"media_anchor_by_ref": {ref: anchor}},
                },
            }
        )

    def select_marks_by_actor(
        self,
        target_actor: str,
        *,
        target_address: Optional[str] = None,
        layer_path: Optional[str] = None,
    ) -> List[str]:
        """Select visible mark refs originally made by ``target_actor`` (`ledger:item:045`)."""
        wanted = str(target_actor or "").strip()
        mat = self.materialize(target_address=target_address, layer_path=layer_path)
        return [p["ref"] for p in mat["paths"] if str(p.get("made_by") or "").strip() == wanted]

    def act_on_marks(
        self,
        refs: Sequence[str],
        *,
        action: str,
        acting_actor: str,
        dx: float = 0.0,
        dy: float = 0.0,
        scale_x: float = 1.0,
        scale_y: float = 1.0,
        rotation_deg: float = 0.0,
        style_ref: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Act on selected marks (including another actor's unlocked marks) while respecting locks (`ledger:item:045`)."""
        acted_refs: List[str] = []
        refused_locked: List[str] = []
        ops: List[Dict[str, Any]] = []
        act = str(action or "").strip().lower()
        for ref in refs:
            try:
                if act == "move":
                    ops.append(self.move_mark(ref, dx, dy, made_by=acting_actor, modality="api"))
                elif act == "transform":
                    ops.append(
                        self.transform_mark(
                            ref, scale_x=scale_x, scale_y=scale_y, rotation_deg=rotation_deg, made_by=acting_actor
                        )
                    )
                elif act == "restyle" and style_ref:
                    entry = self._assert_mark_mutable(ref, acting_actor)
                    ops.append(
                        self.append_operation(
                            {
                                "id": _new_id("mark:restyle"),
                                "target": entry["target"],
                                "tool_ref": "tool:select-move",
                                "made_by": acting_actor,
                                "layer_path": entry.get("layer_path"),
                                "body": {
                                    "coordinate_sets": [],
                                    "effects": {"style_ref_by_ref": {ref: str(style_ref)}},
                                },
                            }
                        )
                    )
                else:
                    raise ValueError(f"Unsupported mark action: {action!r}")
                acted_refs.append(ref)
            except PermissionError:
                refused_locked.append(ref)
        return {"acted_refs": acted_refs, "refused_locked_refs": refused_locked, "operations": ops}

    def search_marks(
        self,
        query: str,
        *,
        mode: str = "all",
        layer_path: Optional[str] = None,
    ) -> List[Dict[str, Any]]:
        """Search marks across all layers by words, look, or sound (`ledger:item:061`)."""
        q = str(query or "").strip().lower()
        if not q:
            return []
        m = str(mode or "all").strip().lower()
        mat = self.materialize(layer_path=layer_path)
        hits: List[Dict[str, Any]] = []
        for p in mat["paths"]:
            matched_modalities: List[str] = []
            matched_fields: List[str] = []
            if m in ("all", "words"):
                txt = p.get("text") if isinstance(p.get("text"), dict) else {}
                for field_name, val in (
                    ("text.content", txt.get("content")),
                    ("made_by", p.get("made_by")),
                    ("layer_path", p.get("layer_path")),
                ):
                    if val and q in str(val).lower():
                        if "words" not in matched_modalities:
                            matched_modalities.append("words")
                        matched_fields.append(field_name)
            if m in ("all", "look"):
                st = p.get("style") if isinstance(p.get("style"), dict) else {}
                for field_name, val in (
                    ("tool_ref", p.get("tool_ref")),
                    ("style_ref", p.get("style_ref")),
                    ("style.stroke", st.get("stroke")),
                    ("style.stroke_token", st.get("stroke_token")),
                    ("style.fill", st.get("fill")),
                    ("style.label", st.get("label")),
                ):
                    if val and q in str(val).lower():
                        if "look" not in matched_modalities:
                            matched_modalities.append("look")
                        matched_fields.append(field_name)
            if m in ("all", "sound"):
                ma = p.get("media_anchor") if isinstance(p.get("media_anchor"), dict) else {}
                if ma.get("media_ref") and q in str(ma.get("media_ref")).lower():
                    matched_modalities.append("sound")
                    matched_fields.append("media_anchor.media_ref")
            if matched_modalities:
                hits.append(
                    {
                        "entity_type": "mark",
                        "ref": p["ref"],
                        "layer_path": p.get("layer_path"),
                        "made_by": p.get("made_by"),
                        "matched_modalities": matched_modalities,
                        "matched_fields": matched_fields,
                        "mark": p,
                    }
                )
        return hits

    def undo(
        self,
        *,
        target_address: Optional[str] = None,
        layer_path: Optional[str] = None,
        made_by: Optional[str] = None,
        only_actor: bool = False,
    ) -> Optional[Dict[str, Any]]:
        mat = self.materialize(target_address=target_address, layer_path=layer_path)
        paths = mat["paths"]
        if only_actor and made_by:
            paths = [p for p in paths if str(p.get("made_by") or "").strip() == str(made_by).strip()]
        if not paths:
            return None
        newest = paths[-1]
        return self.append_operation(
            {
                "id": _new_id("mark:undo"),
                "target": newest["target"],
                "tool_ref": "tool:erase",
                "made_by": made_by,
                "layer_path": newest.get("layer_path") or layer_path,
                "body": {
                    "coordinate_sets": [],
                    "effects": {"hide_refs": [newest["ref"]]},
                },
            }
        )

    def undo_by_actor(
        self,
        made_by: str,
        *,
        count: int = 1,
        target_address: Optional[str] = None,
        layer_path: Optional[str] = None,
        requested_by: Optional[str] = None,
    ) -> List[Dict[str, Any]]:
        """Append-only actor-scoped mark undo (`ledger:item:096`, `ledger:item:052`).

        Hides up to ``count`` of ``made_by``'s most recent visible marks without
        touching any other actor's marks.
        """
        target_actor = str(made_by or "").strip()
        if not target_actor or count <= 0:
            return []

        # First: if target_actor's newest un-undone op is a handwriting-to-text conversion
        # (`tool:handwriting-to-text`), undo it cleanly via append-only `show_refs`.
        undone_op_ids = {
            str(op.get("undo_of_op_id")) for op in self._operations if op.get("is_undo") and op.get("undo_of_op_id")
        }
        ops: List[Dict[str, Any]] = []
        remaining = int(count)
        for op in reversed(self._operations):
            if remaining <= 0:
                break
            if op.get("is_undo") or op.get("is_redo"):
                continue
            if str(op.get("made_by") or "").strip() != target_actor:
                continue
            if str(op.get("id") or "") in undone_op_ids:
                continue
            if op.get("tool_ref") == "tool:handwriting-to-text":
                eff = (op.get("body") or {}).get("effects") or {}
                hrefs = [str(r) for r in (eff.get("hide_refs") or []) if r]
                if hrefs:
                    restore_op = self.append_operation(
                        {
                            "id": _new_id("mark:undo"),
                            "target": op.get("target") or {"address": "screen:primary"},
                            "tool_ref": "tool:handwriting-to-text",
                            "made_by": requested_by or target_actor,
                            "layer_path": op.get("layer_path") or layer_path,
                            "is_undo": True,
                            "undo_target_actor": target_actor,
                            "undo_of_op_id": op["id"],
                            "body": {
                                "coordinate_sets": [],
                                "effects": {"show_refs": hrefs},
                            },
                        }
                    )
                    ops.append(restore_op)
                    remaining -= 1
                    continue
            break

        if remaining <= 0:
            return ops

        mat = self.materialize(target_address=target_address, layer_path=layer_path)
        actor_paths = [p for p in mat["paths"] if str(p.get("made_by") or "").strip() == target_actor]
        if not actor_paths:
            return ops
        to_hide = list(reversed(actor_paths))[:remaining]
        for entry in to_hide:
            op = self.append_operation(
                {
                    "id": _new_id("mark:undo"),
                    "target": entry["target"],
                    "tool_ref": "tool:erase",
                    "made_by": requested_by or target_actor,
                    "layer_path": entry.get("layer_path") or layer_path,
                    "is_undo": True,
                    "undo_target_actor": target_actor,
                    "undo_of_ref": entry["ref"],
                    "body": {
                        "coordinate_sets": [],
                        "effects": {"hide_refs": [entry["ref"]]},
                    },
                }
            )
            ops.append(op)
        return ops

    def redo_by_actor(
        self,
        made_by: str,
        *,
        count: int = 1,
        target_address: Optional[str] = None,
        layer_path: Optional[str] = None,
        requested_by: Optional[str] = None,
    ) -> List[Dict[str, Any]]:
        """Append-only actor-scoped mark redo (`ledger:item:052`).

        Restores up to ``count`` of ``made_by``'s most recently undone marks via
        append-only ``show_refs`` operations, invalidated if ``made_by`` appended a
        newer forward mark operation, and strictly isolated per actor.
        """
        target_actor = str(made_by or "").strip()
        if not target_actor or count <= 0:
            return []

        redone_undo_ids: set[str] = {
            str(op.get("redo_of_undo_id")) for op in self._operations if op.get("is_redo") and op.get("redo_of_undo_id")
        }

        # Find the newest non-undo, non-redo mark creation op by target_actor;
        # any undo strictly older than a new forward creation by the same actor
        # cannot be redone (standard linear undo/redo stack per actor).
        last_forward_idx = -1
        for idx, op in enumerate(self._operations):
            if op.get("is_undo") or op.get("is_redo"):
                continue
            if str(op.get("made_by") or "").strip() != target_actor:
                continue
            body = op.get("body") if isinstance(op.get("body"), dict) else {}
            if body.get("coordinate_sets"):
                last_forward_idx = idx

        ops: List[Dict[str, Any]] = []
        for idx in range(len(self._operations) - 1, last_forward_idx, -1):
            if len(ops) >= int(count):
                break
            uop = self._operations[idx]
            if not uop.get("is_undo"):
                continue
            if str(uop.get("undo_target_actor") or uop.get("made_by") or "").strip() != target_actor:
                continue
            if str(uop.get("id") or "") in redone_undo_ids:
                continue
            if target_address is not None:
                ut = uop.get("target") if isinstance(uop.get("target"), dict) else {}
                if str(ut.get("address") or "") != target_address:
                    continue
            if layer_path is not None and uop.get("layer_path") != layer_path:
                continue
            ref = str(uop.get("undo_of_ref") or "")
            if not ref:
                eff = (uop.get("body") or {}).get("effects") or {}
                hrefs = eff.get("hide_refs") or []
                ref = str(hrefs[0]) if hrefs else ""
            if not ref:
                continue
            redo_op = self.append_operation(
                {
                    "id": _new_id("mark:redo"),
                    "target": uop.get("target") or {"address": "screen:primary"},
                    "tool_ref": "tool:select-move",
                    "made_by": requested_by or target_actor,
                    "layer_path": uop.get("layer_path") or layer_path,
                    "is_redo": True,
                    "redo_target_actor": target_actor,
                    "redo_of_undo_id": uop["id"],
                    "redo_of_ref": ref,
                    "body": {
                        "coordinate_sets": [],
                        "effects": {"show_refs": [ref]},
                    },
                }
            )
            redone_undo_ids.add(str(uop["id"]))
            ops.append(redo_op)
        return ops

    def clear(
        self,
        *,
        target_address: Optional[str] = None,
        layer_path: Optional[str] = None,
        made_by: Optional[str] = None,
    ) -> Optional[Dict[str, Any]]:
        mat = self.materialize(target_address=target_address, layer_path=layer_path)
        if not mat["paths"]:
            return None
        refs = [p["ref"] for p in mat["paths"]]
        return self.append_operation(
            {
                "id": _new_id("mark:clear"),
                "target": {"address": target_address or mat["paths"][0]["target"].get("address", "screen:primary")},
                "tool_ref": "tool:erase",
                "made_by": made_by,
                "layer_path": layer_path,
                "body": {
                    "coordinate_sets": [],
                    "effects": {"hide_refs": refs},
                },
            }
        )

    def move_mark(
        self,
        ref: str,
        dx: float,
        dy: float,
        *,
        target: Optional[Dict[str, Any]] = None,
        made_by: Optional[str] = None,
        layer_path: Optional[str] = None,
        modality: Optional[str] = None,
    ) -> Dict[str, Any]:
        entry = self._find_mark(ref)
        if entry is not None:
            self._assert_mark_mutable(ref, made_by)
        effects: Dict[str, Any] = {"translate_by_ref": {ref: [float(dx), float(dy)]}}
        if modality:
            effects["input_modality"] = str(modality).strip().lower()
        return self.append_operation(
            {
                "id": _new_id("mark:move"),
                "target": target or (entry["target"] if entry else {"address": "screen:primary"}),
                "tool_ref": "tool:select-move",
                "made_by": made_by,
                "layer_path": layer_path or (entry.get("layer_path") if entry else None),
                "body": {
                    "coordinate_sets": [],
                    "effects": effects,
                },
            }
        )

    def recognize_handwriting(
        self,
        refs: List[str],
        *,
        made_by: Optional[str] = None,
        recognizer: Optional[Any] = None,
        hint_text: Optional[str] = None,
        hide_originals: bool = True,
    ) -> Dict[str, Any]:
        """Convert handwritten stroke marks into recognized text + bounding box (`ledger:item:038`).

        Computes the exact bounding box of all referenced ink marks, runs an optional
        pluggable ``recognizer(strokes)`` callback (or reads ``hint_text`` / stroke
        metadata / deterministic geometric stroke recognition), and optionally hides
        the original ink refs via append-only ``hide_refs`` so undo remains lossless.
        """
        if not refs:
            raise ValueError("at least one mark ref is required")
        strokes: List[Dict[str, Any]] = []
        min_x = float("inf")
        min_y = float("inf")
        max_x = float("-inf")
        max_y = float("-inf")
        layer_path: Optional[str] = None
        target: Dict[str, Any] = {"address": "screen:primary"}

        for ref in refs:
            entry = self._find_mark(ref)
            if entry is None:
                raise KeyError(f"mark ref not found: {ref}")
            self._assert_mark_mutable(ref, made_by)
            if layer_path is None:
                layer_path = entry.get("layer_path")
            if entry.get("target"):
                target = copy.deepcopy(entry["target"])
            pts = [
                [float(p["values"][0]), float(p["values"][1])]
                for p in (entry.get("points") or [])
                if isinstance(p, dict) and isinstance(p.get("values"), list) and len(p["values"]) >= 2
            ]
            for px, py in pts:
                min_x = min(min_x, px)
                min_y = min(min_y, py)
                max_x = max(max_x, px)
                max_y = max(max_y, py)
            strokes.append(
                {
                    "ref": ref,
                    "points": pts,
                    "label": entry.get("label") or "",
                    "stroke_text": (entry.get("body") or {}).get("stroke_text")
                    if isinstance(entry.get("body"), dict)
                    else None,
                    "made_by": entry.get("made_by"),
                }
            )

        if min_x == float("inf"):
            min_x, min_y, max_x, max_y = 120.0, 120.0, 360.0, 200.0
        bbox = {
            "x": round(min_x, 2),
            "y": round(min_y, 2),
            "width": round(max(180.0, max_x - min_x + 24.0), 2),
            "height": round(max(96.0, max_y - min_y + 24.0), 2),
        }

        recognized_text = ""
        confidence = 0.0
        engine = "builtin-stroke-geometry"
        if callable(recognizer):
            rec_out = recognizer(strokes)
            if isinstance(rec_out, dict):
                recognized_text = str(rec_out.get("text") or "").strip()
                confidence = float(rec_out.get("confidence", 0.92))
            else:
                recognized_text = str(rec_out or "").strip()
                confidence = 0.92
            engine = "pluggable-recognizer"
        elif hint_text and str(hint_text).strip():
            recognized_text = str(hint_text).strip()
            confidence = 0.95
            engine = "hint-assisted"
        else:
            # Check stroke labels / stroke_text metadata first, then deterministic geometric glyph classifier.
            labeled = [str(s.get("stroke_text") or s.get("label") or "").strip() for s in strokes]
            labeled = [t for t in labeled if t]
            if labeled:
                recognized_text = " ".join(labeled)
                confidence = 0.9
                engine = "stroke-metadata"
            else:
                tokens: List[str] = []
                for s in strokes:
                    pts = s["points"]
                    if len(pts) < 2:
                        tokens.append(".")
                        continue
                    xs = [p[0] for p in pts]
                    ys = [p[1] for p in pts]
                    dx = max(xs) - min(xs)
                    dy = max(ys) - min(ys)
                    start_end = math.hypot(pts[-1][0] - pts[0][0], pts[-1][1] - pts[0][1])
                    path_len = sum(
                        math.hypot(pts[i][0] - pts[i - 1][0], pts[i][1] - pts[i - 1][1]) for i in range(1, len(pts))
                    )
                    if path_len > 20 and start_end < max(dx, dy, 1.0) * 0.35:
                        tokens.append("O")
                    elif dy > dx * 2.2:
                        tokens.append("I")
                    elif dx > dy * 2.2:
                        tokens.append("-")
                    else:
                        tokens.append("L")
                recognized_text = "".join(tokens) or "Note"
                confidence = 0.72

        hide_op: Optional[Dict[str, Any]] = None
        if hide_originals:
            hide_op = self.append_operation(
                {
                    "id": _new_id("mark:hw-convert"),
                    "target": target,
                    "tool_ref": "tool:handwriting-to-text",
                    "made_by": made_by,
                    "layer_path": layer_path or "/workspace/default",
                    "body": {
                        "coordinate_sets": [],
                        "effects": {
                            "hide_refs": list(refs),
                            "handwriting_text": recognized_text,
                        },
                    },
                }
            )

        return {
            "ok": True,
            "text": recognized_text,
            "confidence": round(confidence, 3),
            "engine": engine,
            "bbox": bbox,
            "source_mark_refs": list(refs),
            "layer_path": layer_path or "/workspace/default",
            "made_by": made_by,
            "hide_op": hide_op,
        }

    def snapshot(self) -> Dict[str, Any]:
        return {
            "styles": self.list_styles(),
            "tools": self.list_tools(),
            "operations": self.list_operations(),
        }
