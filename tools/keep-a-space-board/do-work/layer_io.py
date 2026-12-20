"""Canonical Screen Layer Export & External Board Import (`ledger:item:079`, `ledger:item:080`).

- Export any layer as:
  - ``recipe``: deterministic canonical JSON recipe with SHA-256 content digest
  - ``png``: real valid RGB PNG image rasterizing items, borders, links, and marks (pure stdlib zlib/struct)
  - ``pdf``: real valid ``%PDF-1.4`` vector document with items, titles, links, and marks
  - ``video``: real playable MP4 video rendered via ``ffmpeg`` from progressive layer frames
- Import external boards as canonical Screen Layer items, marks, and links:
  - Excalidraw JSON (``.excalidraw``)
  - Figma REST node/frame JSON
  - Miro board items/connectors JSON
"""

from __future__ import annotations

import copy
import hashlib
import json
import math
import os
import shutil
import struct
import subprocess
import tempfile
import zlib
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple


def _now_iso() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def _find_ffmpeg() -> Optional[str]:
    search = os.pathsep.join(
        [
            os.environ.get("PATH", ""),
            os.path.expanduser("~/.local/bin"),
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ]
    )
    return shutil.which("ffmpeg", path=search)


def _compute_layer_bounds(
    items: Sequence[Dict[str, Any]],
    marks: Sequence[Dict[str, Any]],
    *,
    padding: float = 40.0,
) -> Tuple[float, float, float, float]:
    xs: List[float] = []
    ys: List[float] = []
    for item in items:
        x = float(item.get("x", 0.0))
        y = float(item.get("y", 0.0))
        w = max(1.0, float(item.get("width", 200.0)))
        h = max(1.0, float(item.get("height", 120.0)))
        xs.extend([x, x + w])
        ys.extend([y, y + h])
    for mk in marks:
        for pt in mk.get("points") or []:
            vals = pt.get("values") if isinstance(pt, dict) else None
            if isinstance(vals, (list, tuple)) and len(vals) >= 2:
                xs.append(float(vals[0]))
                ys.append(float(vals[1]))
    if not xs or not ys:
        return (0.0, 0.0, 1280.0, 720.0)
    min_x = min(xs) - padding
    min_y = min(ys) - padding
    span_w = max(320.0, (max(xs) - min(xs)) + 2.0 * padding)
    span_h = max(240.0, (max(ys) - min(ys)) + 2.0 * padding)
    return (min_x, min_y, span_w, span_h)


def _png_chunk(chunk_type: bytes, data: bytes) -> bytes:
    body = chunk_type + data
    return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)


def _parse_hex_rgb(color: Optional[str], default: Tuple[int, int, int]) -> Tuple[int, int, int]:
    if not color or not isinstance(color, str):
        return default
    c = color.strip().lstrip("#")
    if len(c) == 3:
        c = "".join(ch * 2 for ch in c)
    if len(c) >= 6:
        try:
            return (int(c[0:2], 16), int(c[2:4], 16), int(c[4:6], 16))
        except ValueError:
            return default
    return default


def _draw_line(
    buf: bytearray,
    width: int,
    height: int,
    x0: int,
    y0: int,
    x1: int,
    y1: int,
    rgb: Tuple[int, int, int],
    thickness: int = 2,
) -> None:
    dx = abs(x1 - x0)
    dy = -abs(y1 - y0)
    sx = 1 if x0 < x1 else -1
    sy = 1 if y0 < y1 else -1
    err = dx + dy
    half = max(0, thickness // 2)
    cx, cy = x0, y0
    r, g, b = rgb
    steps = 0
    max_steps = (width + height) * 2 + 4
    while steps < max_steps:
        steps += 1
        for oy in range(-half, half + 1):
            py = cy + oy
            if 0 <= py < height:
                row_off = py * width * 3
                for ox in range(-half, half + 1):
                    px = cx + ox
                    if 0 <= px < width:
                        idx = row_off + px * 3
                        buf[idx] = r
                        buf[idx + 1] = g
                        buf[idx + 2] = b
        if cx == x1 and cy == y1:
            break
        e2 = 2 * err
        if e2 >= dy:
            err += dy
            cx += sx
        if e2 <= dx:
            err += dx
            cy += sy


def _fill_rect(
    buf: bytearray,
    width: int,
    height: int,
    rx: int,
    ry: int,
    rw: int,
    rh: int,
    fill_rgb: Tuple[int, int, int],
    border_rgb: Tuple[int, int, int],
    border_px: int = 2,
) -> None:
    x0 = max(0, rx)
    y0 = max(0, ry)
    x1 = min(width, rx + max(1, rw))
    y1 = min(height, ry + max(1, rh))
    fr, fg, fb = fill_rgb
    br, bg, bb = border_rgb
    for py in range(y0, y1):
        row_off = py * width * 3
        is_border_y = (py - ry) < border_px or (rx + rw - 1) < x0 or (ry + rh - 1 - py) < border_px
        for px in range(x0, x1):
            is_border = is_border_y or (px - rx) < border_px or (rx + rw - 1 - px) < border_px
            idx = row_off + px * 3
            if is_border:
                buf[idx] = br
                buf[idx + 1] = bg
                buf[idx + 2] = bb
            else:
                buf[idx] = fr
                buf[idx + 1] = fg
                buf[idx + 2] = fb


def render_layer_png_bytes(
    items: Sequence[Dict[str, Any]],
    marks: Sequence[Dict[str, Any]],
    links: Sequence[Dict[str, Any]],
    *,
    width: int = 640,
    height: int = 360,
    bg_rgb: Tuple[int, int, int] = (18, 20, 26),
) -> bytes:
    """Rasterize a Screen Layer into valid RGB PNG bytes using Python stdlib only (`ledger:item:079`)."""
    w = max(64, int(width))
    h = max(64, int(height))
    buf = bytearray(w * h * 3)
    br, bg, bb = bg_rgb
    for i in range(0, len(buf), 3):
        buf[i] = br
        buf[i + 1] = bg
        buf[i + 2] = bb

    min_x, min_y, span_w, span_h = _compute_layer_bounds(items, marks)
    scale = min((w - 24) / span_w, (h - 24) / span_h)
    off_x = (w - span_w * scale) / 2.0
    off_y = (h - span_h * scale) / 2.0

    def tx(x: float) -> int:
        return int(round(off_x + (x - min_x) * scale))

    def ty(y: float) -> int:
        return int(round(off_y + (y - min_y) * scale))

    by_id = {str(it.get("id")): it for it in items}
    for link in links:
        src = by_id.get(str(link.get("from_id")))
        dst = by_id.get(str(link.get("to_id")))
        if src and dst:
            sx = tx(float(src["x"]) + float(src["width"]) / 2.0)
            sy = ty(float(src["y"]) + float(src["height"]) / 2.0)
            ex = tx(float(dst["x"]) + float(dst["width"]) / 2.0)
            ey = ty(float(dst["y"]) + float(dst["height"]) / 2.0)
            _draw_line(buf, w, h, sx, sy, ex, ey, (124, 156, 255), thickness=2)

    for item in items:
        ix = tx(float(item.get("x", 0.0)))
        iy = ty(float(item.get("y", 0.0)))
        iw = max(8, int(round(float(item.get("width", 200.0)) * scale)))
        ih = max(8, int(round(float(item.get("height", 120.0)) * scale)))
        _fill_rect(buf, w, h, ix, iy, iw, ih, (34, 38, 48), (110, 146, 232), border_px=2)
        # Header accent bar
        _fill_rect(buf, w, h, ix + 2, iy + 2, max(4, iw - 4), max(3, min(14, ih // 5)), (54, 62, 82), (54, 62, 82), border_px=0)

    for mk in marks:
        pts = mk.get("points") or []
        style = mk.get("style") if isinstance(mk.get("style"), dict) else {}
        rgb = _parse_hex_rgb(style.get("stroke"), (255, 198, 92))
        coords = [
            (tx(float(p["values"][0])), ty(float(p["values"][1])))
            for p in pts
            if isinstance(p, dict) and isinstance(p.get("values"), (list, tuple)) and len(p["values"]) >= 2
        ]
        for idx in range(len(coords) - 1):
            _draw_line(buf, w, h, coords[idx][0], coords[idx][1], coords[idx + 1][0], coords[idx + 1][1], rgb, thickness=2)
        if mk.get("closed") and len(coords) >= 3:
            _draw_line(buf, w, h, coords[-1][0], coords[-1][1], coords[0][0], coords[0][1], rgb, thickness=2)

    raw_rows = bytearray()
    stride = w * 3
    for y in range(h):
        raw_rows.append(0)  # filter type 0 (None)
        start = y * stride
        raw_rows.extend(buf[start : start + stride])

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    idat = zlib.compress(bytes(raw_rows), level=6)
    return b"\x89PNG\r\n\x1a\n" + _png_chunk(b"IHDR", ihdr) + _png_chunk(b"IDAT", idat) + _png_chunk(b"IEND", b"")


def _pdf_escape(text: str) -> str:
    clean = "".join(ch if 32 <= ord(ch) <= 126 else "?" for ch in str(text or ""))
    return clean.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")


def render_layer_pdf_bytes(
    layer_path: str,
    items: Sequence[Dict[str, Any]],
    marks: Sequence[Dict[str, Any]],
    links: Sequence[Dict[str, Any]],
    *,
    page_width: float = 792.0,
    page_height: float = 612.0,
) -> bytes:
    """Render a Screen Layer into a valid ``%PDF-1.4`` vector document (`ledger:item:079`)."""
    min_x, min_y, span_w, span_h = _compute_layer_bounds(items, marks)
    margin = 48.0
    usable_w = page_width - 2.0 * margin
    usable_h = page_height - 2.0 * margin - 24.0
    scale = min(usable_w / span_w, usable_h / span_h)

    def px(x: float) -> float:
        return round(margin + (x - min_x) * scale, 2)

    def py(y: float) -> float:
        # PDF origin is bottom-left.
        return round(page_height - margin - 24.0 - (y - min_y) * scale, 2)

    ops: List[str] = []
    # Title banner
    ops.append("BT /F1 13 Tf 48 576 Td (" + _pdf_escape(f"Layer: {layer_path} ({len(items)} items, {len(marks)} marks)") + ") Tj ET")

    # Links
    by_id = {str(it.get("id")): it for it in items}
    ops.append("0.35 0.45 0.78 RG 1.2 w")
    for link in links:
        src = by_id.get(str(link.get("from_id")))
        dst = by_id.get(str(link.get("to_id")))
        if src and dst:
            sx = px(float(src["x"]) + float(src["width"]) / 2.0)
            sy = py(float(src["y"]) + float(src["height"]) / 2.0)
            ex = px(float(dst["x"]) + float(dst["width"]) / 2.0)
            ey = py(float(dst["y"]) + float(dst["height"]) / 2.0)
            ops.append(f"{sx} {sy} m {ex} {ey} l S")

    # Items
    for item in items:
        rx = px(float(item.get("x", 0.0)))
        top_y = py(float(item.get("y", 0.0)))
        rw = round(max(16.0, float(item.get("width", 200.0)) * scale), 2)
        rh = round(max(14.0, float(item.get("height", 120.0)) * scale), 2)
        bottom_y = round(top_y - rh, 2)
        ops.append("0.94 0.96 0.99 rg 0.25 0.35 0.60 RG 1 w")
        ops.append(f"{rx} {bottom_y} {rw} {rh} re B")
        title = _pdf_escape(f"{item.get('title') or item.get('kind')} [{item.get('kind')}]")
        ops.append("0.10 0.12 0.16 rg")
        ops.append(f"BT /F1 9 Tf {round(rx + 6, 2)} {round(top_y - 12, 2)} Td ({title}) Tj ET")

    # Marks
    ops.append("0.88 0.38 0.12 RG 1.5 w")
    for mk in marks:
        coords = [
            (px(float(p["values"][0])), py(float(p["values"][1])))
            for p in (mk.get("points") or [])
            if isinstance(p, dict) and isinstance(p.get("values"), (list, tuple)) and len(p["values"]) >= 2
        ]
        if len(coords) >= 2:
            seg = [f"{coords[0][0]} {coords[0][1]} m"]
            for cx, cy in coords[1:]:
                seg.append(f"{cx} {cy} l")
            seg.append("s" if mk.get("closed") else "S")
            ops.append(" ".join(seg))

    stream_bytes = ("\n".join(ops) + "\n").encode("latin-1")
    objects: List[bytes] = [
        b"1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n",
        b"2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n",
        (
            f"3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {int(page_width)} {int(page_height)}] "
            f"/Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>\nendobj\n"
        ).encode("latin-1"),
        b"4 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n",
        f"5 0 obj\n<< /Length {len(stream_bytes)} >>\nstream\n".encode("latin-1") + stream_bytes + b"endstream\nendobj\n",
    ]

    out = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
    offsets: List[int] = [0]
    for obj in objects:
        offsets.append(len(out))
        out.extend(obj)
    xref_pos = len(out)
    out.extend(f"xref\n0 {len(objects) + 1}\n".encode("latin-1"))
    out.extend(b"0000000000 65535 f \n")
    for off in offsets[1:]:
        out.extend(f"{off:010d} 00000 n \n".encode("latin-1"))
    out.extend(
        (
            f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\n"
            f"startxref\n{xref_pos}\n%%EOF\n"
        ).encode("latin-1")
    )
    return bytes(out)


def render_layer_video_bytes(
    items: Sequence[Dict[str, Any]],
    marks: Sequence[Dict[str, Any]],
    links: Sequence[Dict[str, Any]],
    *,
    width: int = 640,
    height: int = 360,
    fps: int = 6,
    duration_s: float = 1.0,
) -> bytes:
    """Render a Screen Layer progressive-reveal clip into a playable MP4 via ``ffmpeg`` (`ledger:item:079`)."""
    ffmpeg = _find_ffmpeg()
    if not ffmpeg:
        raise RuntimeError("ffmpeg binary not found; cannot export MP4 video")

    w = max(64, int(width) - (int(width) % 2))
    h = max(64, int(height) - (int(height) % 2))
    frame_count = max(2, int(round(max(0.5, float(duration_s)) * max(2, int(fps)))))

    with tempfile.TemporaryDirectory(prefix="xdive-layer-video-") as tmp:
        tmp_path = Path(tmp)
        total_steps = max(1, len(items) + len(marks))
        for fidx in range(frame_count):
            progress = (fidx + 1) / frame_count
            visible_count = max(1, int(math.ceil(progress * total_steps)))
            sub_items = list(items)[: min(len(items), visible_count)]
            rem = max(0, visible_count - len(sub_items))
            sub_marks = list(marks)[: min(len(marks), rem)]
            sub_ids = {str(it.get("id")) for it in sub_items}
            sub_links = [lk for lk in links if str(lk.get("from_id")) in sub_ids and str(lk.get("to_id")) in sub_ids]
            png_bytes = render_layer_png_bytes(sub_items, sub_marks, sub_links, width=w, height=h)
            (tmp_path / f"frame_{fidx:04d}.png").write_bytes(png_bytes)

        out_mp4 = tmp_path / "layer.mp4"
        proc = subprocess.run(
            [
                ffmpeg,
                "-y",
                "-framerate",
                str(max(2, int(fps))),
                "-i",
                str(tmp_path / "frame_%04d.png"),
                "-c:v",
                "libx264",
                "-pix_fmt",
                "yuv420p",
                "-movflags",
                "+faststart",
                str(out_mp4),
            ],
            capture_output=True,
            text=True,
            timeout=30,
        )
        if proc.returncode != 0 or not out_mp4.exists():
            raise RuntimeError(f"ffmpeg video export failed: {proc.stderr[-300:]}")
        return out_mp4.read_bytes()


def export_layer(
    board_store: Any,
    marks_store: Any,
    layer_path: str,
    *,
    fmt: str,
    output_path: Optional[Path | str] = None,
    layers: Optional[Sequence[Dict[str, Any]]] = None,
    width: int = 640,
    height: int = 360,
    fps: int = 6,
    duration_s: float = 1.0,
) -> Dict[str, Any]:
    """Export one Screen Layer as ``recipe``, ``png``, ``pdf``, or ``video`` (`ledger:item:079`)."""
    kind = str(fmt or "recipe").strip().lower()
    if kind not in ("recipe", "png", "pdf", "video"):
        raise ValueError(f"Unsupported export format {fmt!r}; expected recipe, png, pdf, or video")

    items = board_store.list(layer_path=layer_path)
    item_ids = {row["id"] for row in items}
    links = [lk for lk in board_store.list_links() if lk.get("from_id") in item_ids and lk.get("to_id") in item_ids]
    comments = {iid: board_store.list_comments(iid) for iid in sorted(item_ids) if board_store.list_comments(iid)}
    reactions = {iid: board_store.list_reactions(iid) for iid in sorted(item_ids) if hasattr(board_store, "list_reactions")}
    mat = marks_store.materialize(layer_path=layer_path)
    marks = mat.get("paths", [])

    if kind == "recipe":
        recipe_body = {
            "schema": "trillion.screen-layer.recipe.v1",
            "exported_at": _now_iso(),
            "layer_path": layer_path,
            "layers": copy.deepcopy(list(layers)) if layers is not None else [{"path": layer_path}],
            "items": items,
            "marks": marks,
            "links": links,
            "comments": comments,
            "reactions": reactions,
        }
        canonical_json = json.dumps(recipe_body, sort_keys=True, indent=2, ensure_ascii=False)
        raw_bytes = canonical_json.encode("utf-8")
        content_type = "application/json"
    elif kind == "png":
        raw_bytes = render_layer_png_bytes(items, marks, links, width=width, height=height)
        content_type = "image/png"
    elif kind == "pdf":
        raw_bytes = render_layer_pdf_bytes(layer_path, items, marks, links)
        content_type = "application/pdf"
    else:
        raw_bytes = render_layer_video_bytes(items, marks, links, width=width, height=height, fps=fps, duration_s=duration_s)
        content_type = "video/mp4"

    digest = hashlib.sha256(raw_bytes).hexdigest()
    written_path: Optional[str] = None
    if output_path is not None:
        dest = Path(output_path)
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(raw_bytes)
        written_path = str(dest)

    result: Dict[str, Any] = {
        "ok": True,
        "format": kind,
        "layer_path": layer_path,
        "content_type": content_type,
        "byte_length": len(raw_bytes),
        "sha256": digest,
        "item_count": len(items),
        "mark_count": len(marks),
        "link_count": len(links),
        "bytes": raw_bytes,
    }
    if written_path is not None:
        result["output_path"] = written_path
    if kind == "recipe":
        result["recipe"] = json.loads(raw_bytes.decode("utf-8"))
    return result


def detect_external_board_format(payload: Dict[str, Any]) -> str:
    """Auto-detect Excalidraw, Figma, or Miro JSON board payloads (`ledger:item:080`)."""
    if not isinstance(payload, dict):
        raise ValueError("Board import payload must be a JSON object")
    if payload.get("type") == "excalidraw" or (
        isinstance(payload.get("elements"), list)
        and any(isinstance(el, dict) and el.get("type") in ("rectangle", "ellipse", "arrow", "freedraw", "text", "diamond", "frame") for el in payload["elements"])
    ):
        return "excalidraw"
    if isinstance(payload.get("document"), dict) or payload.get("type") in ("DOCUMENT", "CANVAS", "FRAME", "COMPONENT", "SECTION", "GROUP"):
        return "figma"
    miro_list = payload.get("data") if isinstance(payload.get("data"), list) else payload.get("items")
    if isinstance(miro_list, list) and any(
        isinstance(row, dict) and row.get("type") in ("sticky_note", "card", "shape", "text", "image", "frame", "connector")
        for row in miro_list
    ):
        return "miro"
    raise ValueError("Unable to detect external board format; pass fmt='excalidraw' | 'figma' | 'miro'")


def import_external_board(
    board_store: Any,
    marks_store: Any,
    payload: Dict[str, Any],
    *,
    fmt: str = "auto",
    layer_path: str = "/imported",
    made_by: str = "actor:importer",
    offset_x: float = 60.0,
    offset_y: float = 60.0,
) -> Dict[str, Any]:
    """Import an Excalidraw, Figma, or Miro board into canonical Screen Layer items, marks, and links (`ledger:item:080`)."""
    detected = detect_external_board_format(payload) if str(fmt or "auto").strip().lower() == "auto" else str(fmt).strip().lower()
    if detected not in ("excalidraw", "figma", "miro"):
        raise ValueError(f"Unsupported external board format: {fmt!r}")

    imported_items: List[Dict[str, Any]] = []
    imported_marks: List[Dict[str, Any]] = []
    imported_links: List[Dict[str, Any]] = []
    ext_to_item_id: Dict[str, str] = {}

    if detected == "excalidraw":
        elements = [el for el in (payload.get("elements") or []) if isinstance(el, dict) and not el.get("isDeleted")]
        pending_arrows: List[Dict[str, Any]] = []
        for el in elements:
            etype = str(el.get("type") or "").lower()
            ex = float(el.get("x", 0.0)) + offset_x
            ey = float(el.get("y", 0.0)) + offset_y
            ew = max(80.0, float(el.get("width", 220.0)))
            eh = max(60.0, float(el.get("height", 120.0)))
            ext_id = str(el.get("id") or "")

            if etype in ("arrow", "line", "freedraw"):
                pending_arrows.append(el)
                continue

            if etype == "text":
                text_val = str(el.get("text") or el.get("originalText") or "").strip()
                item = board_store.put(
                    kind="sticky-note",
                    x=ex,
                    y=ey,
                    width=ew,
                    height=eh,
                    title=(text_val[:42] or "Text"),
                    layer_path=layer_path,
                    made_by=made_by,
                    reason="Imported from Excalidraw",
                    data={"text": text_val, "source_format": "excalidraw", "source_id": ext_id, "color": el.get("strokeColor")},
                )
            elif etype == "image":
                item = board_store.put(
                    kind="image",
                    x=ex,
                    y=ey,
                    width=ew,
                    height=eh,
                    title=str(el.get("name") or "Image"),
                    layer_path=layer_path,
                    made_by=made_by,
                    reason="Imported from Excalidraw",
                    data={"src": el.get("fileId") or el.get("url") or "", "source_format": "excalidraw", "source_id": ext_id},
                )
            else:
                label = str(el.get("name") or el.get("label") or el.get("text") or f"Excalidraw {etype}").strip()
                item = board_store.put(
                    kind="note" if etype != "frame" else "board",
                    x=ex,
                    y=ey,
                    width=ew,
                    height=eh,
                    title=label,
                    layer_path=layer_path,
                    made_by=made_by,
                    reason="Imported from Excalidraw",
                    data={"text": label, "shape": etype, "source_format": "excalidraw", "source_id": ext_id, "color": el.get("backgroundColor")},
                )
            if el.get("angle"):
                deg = math.degrees(float(el["angle"])) % 360.0
                if abs(deg) > 1e-3:
                    item = board_store.rotate(item["id"], deg, made_by=made_by)
            imported_items.append(item)
            if ext_id:
                ext_to_item_id[ext_id] = item["id"]

        for el in pending_arrows:
            etype = str(el.get("type") or "line").lower()
            bx = float(el.get("x", 0.0)) + offset_x
            by = float(el.get("y", 0.0)) + offset_y
            raw_pts = el.get("points") or [[0, 0], [float(el.get("width", 100.0)), float(el.get("height", 0.0))]]
            abs_pts = [[bx + float(p[0]), by + float(p[1])] for p in raw_pts if isinstance(p, (list, tuple)) and len(p) >= 2]
            if len(abs_pts) >= 2:
                op = marks_store.append_legacy_mark(
                    {
                        "shape": "arrow" if etype == "arrow" else ("pen" if etype == "freedraw" else "line"),
                        "points": abs_pts,
                        "color": el.get("strokeColor"),
                        "made_by": made_by,
                        "layer_path": layer_path,
                    }
                )
                imported_marks.append(op)
            start_bind = el.get("startBinding") if isinstance(el.get("startBinding"), dict) else {}
            end_bind = el.get("endBinding") if isinstance(el.get("endBinding"), dict) else {}
            from_iid = ext_to_item_id.get(str(start_bind.get("elementId") or ""))
            to_iid = ext_to_item_id.get(str(end_bind.get("elementId") or ""))
            if from_iid and to_iid:
                imported_links.append(board_store.link_items(from_iid, to_iid, label=str(el.get("label") or ""), made_by=made_by))

    elif detected == "figma":
        root = payload.get("document") if isinstance(payload.get("document"), dict) else payload
        collected: List[Dict[str, Any]] = []

        def _walk(node: Dict[str, Any]) -> None:
            if not isinstance(node, dict) or node.get("visible") is False:
                return
            ntype = str(node.get("type") or "").upper()
            bbox = node.get("absoluteBoundingBox")
            if isinstance(bbox, dict) and ntype not in ("DOCUMENT", "CANVAS"):
                collected.append(node)
            for child in node.get("children") or []:
                if isinstance(child, dict):
                    _walk(child)

        _walk(root)
        min_fx = min((float(n["absoluteBoundingBox"].get("x", 0.0)) for n in collected), default=0.0)
        min_fy = min((float(n["absoluteBoundingBox"].get("y", 0.0)) for n in collected), default=0.0)

        for node in collected:
            ntype = str(node.get("type") or "").upper()
            bbox = node["absoluteBoundingBox"]
            nx = (float(bbox.get("x", 0.0)) - min_fx) + offset_x
            ny = (float(bbox.get("y", 0.0)) - min_fy) + offset_y
            nw = max(80.0, float(bbox.get("width", 240.0)))
            nh = max(60.0, float(bbox.get("height", 120.0)))
            nid = str(node.get("id") or "")
            name = str(node.get("name") or ntype)

            if ntype in ("VECTOR", "LINE"):
                op = marks_store.append_legacy_mark(
                    {
                        "shape": "line" if ntype == "LINE" else "rect",
                        "x": nx,
                        "y": ny,
                        "width": nw,
                        "height": nh,
                        "made_by": made_by,
                        "layer_path": layer_path,
                    }
                )
                imported_marks.append(op)
                continue

            if ntype == "TEXT":
                chars = str(node.get("characters") or name)
                item = board_store.put(
                    kind="sticky-note",
                    x=nx,
                    y=ny,
                    width=nw,
                    height=nh,
                    title=name,
                    layer_path=layer_path,
                    made_by=made_by,
                    reason="Imported from Figma",
                    data={"text": chars, "source_format": "figma", "figma_node_id": nid, "figma_type": ntype},
                )
            elif ntype == "FRAME":
                item = board_store.put(
                    kind="board",
                    x=nx,
                    y=ny,
                    width=nw,
                    height=nh,
                    title=name,
                    layer_path=layer_path,
                    made_by=made_by,
                    reason="Imported from Figma",
                    data={"source_format": "figma", "figma_node_id": nid, "figma_type": ntype},
                )
            else:
                fills = node.get("fills") if isinstance(node.get("fills"), list) else []
                has_img = any(isinstance(f, dict) and f.get("type") == "IMAGE" for f in fills)
                item = board_store.put(
                    kind="image" if has_img else "note",
                    x=nx,
                    y=ny,
                    width=nw,
                    height=nh,
                    title=name,
                    layer_path=layer_path,
                    made_by=made_by,
                    reason="Imported from Figma",
                    data={"text": name, "source_format": "figma", "figma_node_id": nid, "figma_type": ntype},
                )
            imported_items.append(item)
            if nid:
                ext_to_item_id[nid] = item["id"]

    elif detected == "miro":
        raw_rows = payload.get("data") if isinstance(payload.get("data"), list) else (payload.get("items") or [])
        connectors: List[Dict[str, Any]] = []
        for row in raw_rows:
            if not isinstance(row, dict):
                continue
            mtype = str(row.get("type") or "").lower()
            if mtype == "connector":
                connectors.append(row)
                continue
            pos = row.get("position") if isinstance(row.get("position"), dict) else {}
            geo = row.get("geometry") if isinstance(row.get("geometry"), dict) else {}
            rdata = row.get("data") if isinstance(row.get("data"), dict) else {}
            mx = float(pos.get("x", 0.0)) + offset_x
            my = float(pos.get("y", 0.0)) + offset_y
            mw = max(80.0, float(geo.get("width", 260.0)))
            mh = max(60.0, float(geo.get("height", 160.0)))
            mid = str(row.get("id") or "")
            content = str(rdata.get("content") or rdata.get("title") or rdata.get("description") or mtype)
            title = str(rdata.get("title") or content[:42] or mtype)

            kind_map = {
                "sticky_note": "sticky-note",
                "card": "note",
                "text": "note",
                "shape": "note",
                "image": "image",
                "frame": "board",
            }
            item = board_store.put(
                kind=kind_map.get(mtype, "note"),
                x=mx,
                y=my,
                width=mw,
                height=mh,
                title=title,
                layer_path=layer_path,
                made_by=made_by,
                reason="Imported from Miro",
                data={
                    "text": content,
                    "src": rdata.get("imageUrl") or rdata.get("url") or "",
                    "source_format": "miro",
                    "miro_id": mid,
                    "miro_type": mtype,
                },
            )
            imported_items.append(item)
            if mid:
                ext_to_item_id[mid] = item["id"]

        for conn in connectors:
            s_id = str((conn.get("startItem") or {}).get("id") or "")
            e_id = str((conn.get("endItem") or {}).get("id") or "")
            from_iid = ext_to_item_id.get(s_id)
            to_iid = ext_to_item_id.get(e_id)
            if from_iid and to_iid:
                caps = conn.get("captions") if isinstance(conn.get("captions"), list) else []
                cap_text = str(caps[0].get("content") or "") if caps and isinstance(caps[0], dict) else ""
                imported_links.append(board_store.link_items(from_iid, to_iid, label=cap_text, made_by=made_by))

    return {
        "ok": True,
        "format": detected,
        "layer_path": layer_path,
        "imported_items": imported_items,
        "imported_marks": imported_marks,
        "imported_links": imported_links,
        "counts": {
            "items": len(imported_items),
            "marks": len(imported_marks),
            "links": len(imported_links),
        },
    }


# ---------------------------------------------------------------------------
# Voice Ramble -> Incremental Mind Map (`ledger:item:090`)
# ---------------------------------------------------------------------------
_RAMBLE_SPLIT_RE = __import__("re").compile(
    r"(?:[.!?;]\s+|\b(?:and also|also|then|next|second|third|finally|because|plus|on top of that|another thing is)\b[:,]?\s+)",
    __import__("re").IGNORECASE,
)


def build_voice_ramble_mindmap(
    board_store: Any,
    utterance: str,
    *,
    made_by: str = "actor:ai",
    layer_path: str = "/workspace/default",
    map_id: Optional[str] = None,
    root_title: Optional[str] = None,
    origin_x: float = 520.0,
    origin_y: float = 340.0,
) -> Dict[str, Any]:
    """Turn a streaming voice ramble into an incremental radial mind map (`ledger:item:090`).

    Safe to call repeatedly with new spoken chunks using the same ``map_id``:
    preserves the existing root node, appends only new branch nodes, lays branches
    out radially around the root, and links every branch back to the root.
    """
    import math as _math

    text = str(utterance or "").strip()
    if not text:
        raise ValueError("utterance is required")

    mid = str(map_id or f"mindmap:{hashlib.sha256(text.encode('utf-8')).hexdigest()[:10]}")
    raw_clauses = [c.strip(" ,:-–—\t\n") for c in _RAMBLE_SPLIT_RE.split(text) if c and c.strip(" ,:-–—\t\n")]
    if not raw_clauses:
        raw_clauses = [text]

    existing_items = [
        it
        for it in board_store.list(layer_path=layer_path)
        if isinstance(it.get("data"), dict) and it["data"].get("mindmap_id") == mid
    ]
    root_item = next((it for it in existing_items if it["data"].get("mindmap_role") == "root"), None)
    existing_branches = [it for it in existing_items if it["data"].get("mindmap_role") == "branch"]
    existing_keys = {str(it["data"].get("branch_key") or "").lower() for it in existing_branches}

    if root_item is None:
        inferred_root = str(root_title or raw_clauses[0][:64])
        branch_clauses = raw_clauses[1:] if (root_title is None and len(raw_clauses) > 1) else raw_clauses
        root_item = board_store.put(
            kind="sticky-note",
            title=inferred_root,
            x=float(origin_x),
            y=float(origin_y),
            width=260.0,
            height=130.0,
            layer_path=layer_path,
            made_by=made_by,
            reason=f"Voice ramble mind map root ({mid})",
            data={
                "text": inferred_root,
                "tone": "accent",
                "mindmap_id": mid,
                "mindmap_role": "root",
                "utterance_history": [text],
            },
        )
    else:
        branch_clauses = raw_clauses
        hist = list(root_item["data"].get("utterance_history") or [])
        hist.append(text)
        board_store.patch_data(root_item["id"], {"utterance_history": hist}, made_by=made_by)

    rx = float(root_item.get("x", origin_x))
    ry = float(root_item.get("y", origin_y))

    new_branches: List[Dict[str, Any]] = []
    new_links: List[Dict[str, Any]] = []
    total_before = len(existing_branches)

    for clause in branch_clauses:
        key = " ".join(clause.lower().split())[:80]
        if not key or key in existing_keys:
            continue
        existing_keys.add(key)
        idx = total_before + len(new_branches)
        ring = idx // 6
        slot = idx % 6
        angle = (slot * (_math.pi * 2.0 / 6.0)) - (_math.pi / 2.0) + (ring * 0.35)
        radius_x = 340.0 + ring * 240.0
        radius_y = 220.0 + ring * 160.0
        bx = round(rx + _math.cos(angle) * radius_x, 2)
        by = round(ry + _math.sin(angle) * radius_y, 2)
        short_title = clause[:48] + ("…" if len(clause) > 48 else "")

        branch = board_store.put(
            kind="note",
            title=short_title,
            x=bx,
            y=by,
            width=240.0,
            height=120.0,
            layer_path=layer_path,
            made_by=made_by,
            reason=f"Voice ramble branch {idx + 1}",
            data={
                "text": clause,
                "mindmap_id": mid,
                "mindmap_role": "branch",
                "branch_key": key,
                "branch_index": idx,
            },
        )
        link = board_store.link_items(
            root_item["id"],
            branch["id"],
            label=f"branch {idx + 1}",
            made_by=made_by,
        )
        new_branches.append(branch)
        new_links.append(link)

    all_branches = existing_branches + new_branches
    return {
        "ok": True,
        "map_id": mid,
        "layer_path": layer_path,
        "root": board_store.get(root_item["id"]) or root_item,
        "branches": all_branches,
        "new_branches": new_branches,
        "new_links": new_links,
        "total_nodes": 1 + len(all_branches),
    }
