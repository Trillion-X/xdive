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
from typing import Any, Dict, Iterable, List, Optional, Sequence, Tuple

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
                    "order": cset.get("order") if isinstance(cset.get("order"), (int, float)) else op.get("sequence", idx),
                    "closed": bool(cset.get("closed", False)),
                    "points": pts,
                    "style": resolved_style,
                }
                head = cset.get("head") or body.get("head")
                if isinstance(head, dict):
                    entry["head"] = copy.deepcopy(head)
                txt = cset.get("text") or body.get("text")
                if isinstance(txt, dict):
                    entry["text"] = copy.deepcopy(txt)
                paths_by_ref[ref] = entry

            effects = body.get("effects") if isinstance(body.get("effects"), dict) else {}
            for ref in effects.get("hide_refs") or effects.get("hideRefs") or []:
                if isinstance(ref, str) and ref:
                    hidden_refs.add(ref)
            style_by_ref = effects.get("style_ref_by_ref") or effects.get("styleRefByRef") or {}
            if isinstance(style_by_ref, dict):
                for ref, sref in style_by_ref.items():
                    if ref in paths_by_ref and isinstance(sref, str):
                        paths_by_ref[ref]["style_ref"] = sref
                        if sref in styles_by_id:
                            paths_by_ref[ref]["style"] = copy.deepcopy(styles_by_id[sref])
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

        visible = sorted(
            (p for ref, p in paths_by_ref.items() if ref not in hidden_refs),
            key=lambda p: (p["order"], p["ref"]),
        )
        return {
            "target_address": target_address,
            "layer_path": layer_path,
            "paths": visible,
            "hidden_refs": sorted(hidden_refs),
            "operations_count": len(self._operations),
        }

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
        """Append-only actor-scoped mark undo (`ledger:item:096`).

        Hides up to ``count`` of ``made_by``'s most recent visible marks without
        touching any other actor's marks.
        """
        target_actor = str(made_by or "").strip()
        if not target_actor or count <= 0:
            return []
        mat = self.materialize(target_address=target_address, layer_path=layer_path)
        actor_paths = [p for p in mat["paths"] if str(p.get("made_by") or "").strip() == target_actor]
        if not actor_paths:
            return []
        to_hide = list(reversed(actor_paths))[: int(count)]
        ops: List[Dict[str, Any]] = []
        for entry in to_hide:
            op = self.append_operation(
                {
                    "id": _new_id("mark:undo"),
                    "target": entry["target"],
                    "tool_ref": "tool:erase",
                    "made_by": requested_by or target_actor,
                    "layer_path": entry.get("layer_path") or layer_path,
                    "body": {
                        "coordinate_sets": [],
                        "effects": {"hide_refs": [entry["ref"]]},
                    },
                }
            )
            ops.append(op)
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
    ) -> Dict[str, Any]:
        return self.append_operation(
            {
                "id": _new_id("mark:move"),
                "target": target or {"address": "screen:primary"},
                "tool_ref": "tool:select-move",
                "made_by": made_by,
                "layer_path": layer_path,
                "body": {
                    "coordinate_sets": [],
                    "effects": {"translate_by_ref": {ref: [float(dx), float(dy)]}},
                },
            }
        )

    def snapshot(self) -> Dict[str, Any]:
        return {
            "styles": self.list_styles(),
            "tools": self.list_tools(),
            "operations": self.list_operations(),
        }
