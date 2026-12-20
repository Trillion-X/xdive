"""Live Screen-Layer HTTP + WebSocket Host Bridge.

Composes all canonical BUDAG owners on one loopback HTTP+WebSocket port
(default `127.0.0.1:8766`, or next free port; published to `~/.xdive/screen-layer-url`
and control-socket `status`/`hello`):

- `tools/screens/show/built/screen-layer-host.{html,js,css}` served at `/`
- ALL THREE CANONICAL SCREEN LEVELS (`tools/screens/README.md`):
  - Level 1: Built tool-owned browser modules served at `/pages/tool:<name>/<path>`
    with strict path-traversal & symlink protection (`show/load-screen.mjs` + `sharedStyles`).
  - Level 2: Declarative A2UI v0.9 surfaces (`show/a2ui.ts`: `mountA2UIScreen` + `createCatalog`
    + CopilotKit React `A2uiSurface` + `@a2ui/web_core/v0_9`) + `build-a-screen-from-patches`
    RFC 6902 append-only version tree & Revert.
  - Level 3: Reviewed custom HTML/JS/CSS served at `/pages/level3/<tool>/<path>` with
    per-load lowercase `sha256` verification against `approved-screen-files.json`,
    separate opaque browser origin (`sandbox allow-scripts`, NO `allow-same-origin`),
    and optional single declared loopback `stylesheet`.
- Unified `decisions` + `put` + `proactive-next-step` cards flowing into `SpaceBoardStore`
  as canonical A2UI v0.9 `DecisionCard` surfaces with `source_refs[]`, open DATA `choices[]`,
  deterministic `~/.xdive/auto-approve-rules.json` rules, and modality-agnostic `decision_respond`.
- `tools/addressed-marks/do-work/marks_store.py` (`AddressedMarksStore` at `~/.xdive/addressed-marks/`)
- `tools/keep-a-space-board/do-work/board_store.py` (`SpaceBoardStore` at `~/.xdive/space-board/` + `item-kinds.json`)
- `src/xdive/server/space_layers.py` (canonical `tools/share-cursors-between-people-and-computers/do-work/space_layer.py`)
"""

from __future__ import annotations

import asyncio
import copy
import hashlib
import hmac
import json
import os
import re
import shutil
import socket
import subprocess
import urllib.parse
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

import uvicorn
from starlette.applications import Starlette
from starlette.requests import Request
from starlette.responses import JSONResponse, Response
from starlette.routing import Route, WebSocketRoute
from starlette.websockets import WebSocket, WebSocketDisconnect

from .. import marks_adapter, tools_root
from .._budag import load_tool_file, tool_dir
from . import space_layers

DEFAULT_HOST = "127.0.0.1"
DEFAULT_PORT = 8766
DEFAULT_SPACE_ID = "xdive-screen-layer"
XDIVE_A2UI_CATALOG_ID = "urn:xdive:screen-layer:v0.9"
_NODE_SEARCH = ("/opt/homebrew/bin", "/usr/local/bin", os.path.expanduser("~/.nvm/versions/node/v25.3.0/bin"))

_CARD_NAME = "what-this-tool-does-and-how-to-run-it.json"
_TOOL_NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]*$")
_FILE_PART_RE = re.compile(r"^[A-Za-z0-9_-][A-Za-z0-9_. -]*$")
_SHA256_LOWER_RE = re.compile(r"^[0-9a-f]{64}$")
_STYLESHEET_ADDR_RE = re.compile(r"^/pages/tool:[a-z0-9][a-z0-9-]*/[A-Za-z0-9_./-]+\.css$")
_MAX_PAGE_BYTES = 32 * 1024 * 1024

_CONTENT_TYPES: dict[str, str] = {
    ".html": "text/html; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".js": "text/javascript; charset=utf-8",
    ".mjs": "text/javascript; charset=utf-8",
    ".json": "application/json",
    ".svg": "image/svg+xml",
    ".png": "image/png",
    ".webp": "image/webp",
    ".jpeg": "image/jpeg",
    ".jpg": "image/jpeg",
    ".ico": "image/x-icon",
    ".woff2": "font/woff2",
    ".wasm": "application/wasm",
    ".txt": "text/plain; charset=utf-8",
}

_PAGE_SECURITY_HEADERS: dict[str, str] = {
    "cache-control": "no-store",
    "content-security-policy": (
        "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; "
        "base-uri 'none'; object-src 'none'; img-src 'self' data:; "
        "frame-ancestors 'self'; form-action 'self'"
    ),
    "referrer-policy": "no-referrer",
    "x-content-type-options": "nosniff",
}

DEFAULT_DECISION_CHOICES: list[dict[str, Any]] = [
    {"id": "approve", "label": "Approve", "kind": "approve", "variant": "primary", "shortcut": "Enter"},
    {
        "id": "always_auto_run",
        "label": "Approve & always auto-run this rule",
        "kind": "always_auto_run",
        "variant": "secondary",
    },
    {"id": "jump_to_worker", "label": "Jump to worker", "kind": "jump_to_worker", "variant": "ghost"},
    {"id": "dismiss", "label": "Dismiss", "kind": "dismiss", "variant": "danger", "shortcut": "Esc"},
]

_board_mod = load_tool_file(
    "keep-a-space-board",
    "do-work/board_store.py",
    module_name="xdive_canonical_board_store",
)
SpaceBoardStore = _board_mod.SpaceBoardStore
load_item_kinds = _board_mod.load_item_kinds

_room_ask_mod = load_tool_file(
    "serve-a-page-on-this-computer-with-a-token",
    "do-work/room_ask.py",
    module_name="xdive_canonical_room_ask",
)


def _now_iso() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def _find_node() -> str | None:
    path = os.pathsep.join([os.environ.get("PATH", ""), *_NODE_SEARCH])
    return shutil.which("node", path=path)


_RECIPE_RUNNER = """
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
const { mod, op, tree, args } = JSON.parse(readFileSync(0, 'utf8'));
const m = await import(pathToFileURL(mod).href);
try {
  let out;
  if (op === 'create') {
    out = { ok: true, tree: m.createVersionTree(args.recipe, { actor: args.actor, note: args.note || '' }) };
  } else if (op === 'patch') {
    const res = m.applyChildPatch(tree, args.parent_version_id || tree.headId, args.actor, args.ops, { note: args.note || '' });
    out = { ok: true, tree: res.tree, version: res.version };
  } else if (op === 'revert') {
    const res = m.revertToVersion(tree, args.target_version_id, args.actor, { note: args.note || '' });
    out = { ok: true, tree: res.tree, version: res.version };
  } else {
    out = { ok: false, error: 'unknown op: ' + op };
  }
  process.stdout.write(JSON.stringify(out));
} catch (err) {
  process.stdout.write(JSON.stringify({ ok: false, error: String(err?.message ?? err) }));
}
"""


def _run_recipe_versions(op: str, tree: dict[str, Any] | None, args: dict[str, Any]) -> dict[str, Any]:
    """Execute strict RFC 6902 recipe version ops via canonical `recipe-versions.mjs`."""
    node = _find_node()
    mod_path = (tool_dir("build-a-screen-from-patches") / "read-data" / "recipe-versions.mjs").resolve()
    if not node or not mod_path.is_file():
        raise RuntimeError(f"canonical recipe-versions.mjs unavailable ({mod_path})")
    payload = {"mod": str(mod_path), "op": op, "tree": tree, "args": args}
    proc = subprocess.run(
        [node, "--input-type=module", "-e", _RECIPE_RUNNER],
        input=json.dumps(payload),
        capture_output=True,
        text=True,
        timeout=10,
        check=True,
    )
    out = json.loads(proc.stdout)
    if not out.get("ok"):
        raise ValueError(out.get("error") or f"recipe-versions {op} refused")
    return out


def _pick_free_port(host: str, preferred: int) -> int:
    if preferred > 0:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                sock.bind((host, preferred))
                return preferred
            except OSError:
                pass
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind((host, 0))
        return int(sock.getsockname()[1])


def _normalize_tool_id(tool: str) -> str:
    s = str(tool or "").strip()
    return s if s.startswith("tool:") else f"tool:{s}"


def _is_valid_stylesheet_address(address: str | None) -> bool:
    if not address or not isinstance(address, str):
        return False
    s = address.strip()
    if ".." in s or "%2f" in s.lower() or "%5c" in s.lower():
        return False
    return bool(_STYLESHEET_ADDR_RE.match(s))


def _is_a2ui_v09(messages: Any) -> bool:
    return (
        isinstance(messages, list)
        and len(messages) > 0
        and all(isinstance(m, dict) and m.get("version") == "v0.9" for m in messages)
    )


def build_decision_a2ui_messages(decision: dict[str, Any]) -> list[dict[str, Any]]:
    """Build canonical Level-2 A2UI v0.9 messages for a DecisionCard surface."""
    decision_id = str(decision.get("decision_id") or decision.get("id") or f"dec:{uuid.uuid4().hex[:10]}")
    surface_id = f"surface:{decision_id}"
    comp: dict[str, Any] = {
        "id": "root",
        "component": "DecisionCard",
        "decisionId": decision_id,
        "title": str(decision.get("title") or "Decision Required"),
        "summary": str(decision.get("summary") or decision.get("text") or ""),
        "madeBy": str(decision.get("made_by") or "actor:system"),
        "status": str(decision.get("status") or "pending"),
        "sourceRefs": copy.deepcopy(decision.get("source_refs") or []),
        "choices": copy.deepcopy(decision.get("choices") or DEFAULT_DECISION_CHOICES),
    }
    if decision.get("worker_id"):
        comp["workerId"] = str(decision["worker_id"])
    if decision.get("rule_pattern"):
        comp["rulePattern"] = str(decision["rule_pattern"])
    if decision.get("chosen_id"):
        comp["chosenId"] = str(decision["chosen_id"])
    if isinstance(decision.get("confidence"), (int, float)):
        comp["confidence"] = float(decision["confidence"])

    return [
        {
            "version": "v0.9",
            "createSurface": {
                "surfaceId": surface_id,
                "catalogId": XDIVE_A2UI_CATALOG_ID,
            },
        },
        {
            "version": "v0.9",
            "updateComponents": {
                "surfaceId": surface_id,
                "components": [comp],
            },
        },
    ]


class ScreenLayerBridge:
    """Loopback HTTP + WebSocket bridge uniting addressed-marks, space-board, space-layers, screens (L1/L2/L3), and decisions."""

    def __init__(
        self,
        *,
        data_dir: str | Path | None = None,
        host: str = DEFAULT_HOST,
        port: int = DEFAULT_PORT,
        url_file: str | Path | None = None,
        write_url_file: bool = True,
        space_store: Any | None = None,
        tools_roots: list[str | Path] | None = None,
        approved_screen_files_path: str | Path | None = None,
        auto_approve_rules_path: str | Path | None = None,
        on_decision_response: Callable[[dict[str, Any]], Any] | None = None,
        step_rows_provider: Callable[[], list[dict[str, Any]]] | None = None,
    ) -> None:
        base = Path(data_dir).expanduser() if data_dir is not None else (Path.home() / ".xdive")
        self.data_dir = base
        self.host = host
        self.preferred_port = int(port)
        self.port: int = 0
        self.url_file = Path(url_file).expanduser() if url_file is not None else (base / "screen-layer-url")
        self.write_url_file = bool(write_url_file)

        # Tool roots for Level 1 (/pages/tool:<name>/<path>) and Level 3 (/pages/level3/<tool>/<path>)
        roots: list[Path] = []
        if tools_roots:
            for r in tools_roots:
                roots.append(Path(r).expanduser().resolve())
        default_tools_root = tools_root.root().resolve()
        if default_tools_root not in roots:
            roots.append(default_tools_root)
        self.tools_roots: list[Path] = roots

        self.approved_screen_files_path: Path = (
            Path(approved_screen_files_path).expanduser()
            if approved_screen_files_path is not None
            else (base / "approved-screen-files.json")
        )
        self.auto_approve_rules_path: Path = (
            Path(auto_approve_rules_path).expanduser()
            if auto_approve_rules_path is not None
            else (base / "auto-approve-rules.json")
        )
        self._on_decision_response = on_decision_response
        self._step_rows_provider = step_rows_provider

        self.marks_store = marks_adapter.AddressedMarksStore(base / "addressed-marks")
        self.board_store = SpaceBoardStore(base / "space-board")
        self.item_kinds = load_item_kinds(
            (tool_dir("keep-a-space-board") / "read-data" / "item-kinds.json").resolve()
        )
        self.space_store = space_store if space_store is not None else space_layers.new_store()
        self.space_store.configure_space(DEFAULT_SPACE_ID, owner="actor:local", title="xdive Screen Layer")
        self.space_store.grant(
            {"space_id": DEFAULT_SPACE_ID, "actor_id": "actor:local", "role": "owner", "state": "active"}
        )

        # Layer metadata rows (synchronized with SpaceLayer grants/items; actor-agnostic DATA).
        self._layers: list[dict[str, Any]] = [
            {
                "path": "/workspace/default",
                "name": "Default",
                "made_by": "actor:local",
                "visible": True,
                "locked": False,
                "opacity": 1.0,
            }
        ]
        self._active_layer_path: str = "/workspace/default"
        self._recipe_trees: dict[str, dict[str, Any]] = {}
        self._decisions: dict[str, dict[str, Any]] = {}
        self._hydrate_recipes_from_board()

        self._ws_clients: set[WebSocket] = set()
        self._server: uvicorn.Server | None = None
        self._server_task: asyncio.Task[None] | None = None
        self._built_dir = (tool_dir("screens") / "show" / "built").resolve()
        self.app = self._build_app()

    def _hydrate_recipes_from_board(self) -> None:
        for item in self.board_store.list():
            data = item.get("data")
            if isinstance(data, dict):
                if isinstance(data.get("version_tree"), dict):
                    self._recipe_trees[item["id"]] = copy.deepcopy(data["version_tree"])
                dec_id = data.get("decision_id")
                if isinstance(dec_id, str) and dec_id:
                    self._decisions[dec_id] = {
                        "decision_id": dec_id,
                        "item_id": item["id"],
                        "title": item.get("title") or "Decision Required",
                        "summary": str(data.get("summary") or ""),
                        "made_by": item.get("made_by") or "actor:system",
                        "worker_id": data.get("worker_id"),
                        "rule_pattern": data.get("rule_pattern"),
                        "tool": data.get("tool"),
                        "action_kind": data.get("action_kind"),
                        "source_refs": copy.deepcopy(data.get("source_refs") or []),
                        "choices": copy.deepcopy(data.get("choices") or DEFAULT_DECISION_CHOICES),
                        "status": str(data.get("status") or "pending"),
                        "chosen_id": data.get("chosen_id"),
                        "responses": copy.deepcopy(data.get("responses") or []),
                    }

    @property
    def url(self) -> str:
        return f"http://{self.host}:{self.port}" if self.port else ""

    @property
    def ws_url(self) -> str:
        return f"ws://{self.host}:{self.port}/ws" if self.port else ""

    # ---------------------------------------------------------------- Level 1 & Level 3 file security & approvals

    def _find_tool_pages_descriptor(self, tool_name: str) -> tuple[Path, Path, dict[str, Any]] | None:
        """Locate owning tool folder and validate its `what-this-tool-does-and-how-to-run-it.json` declaration."""
        if not _TOOL_NAME_RE.match(tool_name):
            return None
        tool_id = f"tool:{tool_name}"
        for root_dir in self.tools_roots:
            if not root_dir.is_dir():
                continue
            candidate = root_dir / tool_name
            if not candidate.exists() or candidate.is_symlink():
                continue
            try:
                root_real = root_dir.resolve(strict=True)
                tool_real = candidate.resolve(strict=True)
                tool_real.relative_to(root_real)
            except (OSError, ValueError):
                continue
            if tool_real != (root_real / tool_name):
                continue
            card_path = tool_real / _CARD_NAME
            if not card_path.is_file() or card_path.is_symlink():
                continue
            try:
                declaration = json.loads(card_path.read_text(encoding="utf-8"))
            except (OSError, json.JSONDecodeError):
                continue
            row: dict[str, Any] | None = None
            records = declaration.get("records")
            if isinstance(records, list):
                for rec in records:
                    payload = rec.get("payload") if isinstance(rec, dict) else None
                    if (
                        isinstance(payload, dict)
                        and payload.get("id") == tool_id
                        and isinstance((payload.get("invoke") or {}).get("pages"), dict)
                    ):
                        row = payload
                        break
            if row is None and isinstance(declaration, dict):
                row = declaration
            pages = (row or {}).get("invoke", {}).get("pages") if isinstance(row, dict) else None
            if not isinstance(pages, dict):
                continue
            if pages.get("package") != tool_name:
                continue
            folder_name = pages.get("folder")
            if not isinstance(folder_name, str) or not folder_name.strip():
                continue
            folder_parts = folder_name.split("/")
            if any(not _FILE_PART_RE.match(p) for p in folder_parts):
                continue
            folder_candidate = tool_real.joinpath(*folder_parts)
            # Refuse symlinked intermediate/target directories
            cur = tool_real
            symlink_found = False
            for part in folder_parts:
                cur = cur / part
                if cur.is_symlink():
                    symlink_found = True
                    break
            if symlink_found or not folder_candidate.is_dir():
                continue
            try:
                folder_real = folder_candidate.resolve(strict=True)
                folder_real.relative_to(tool_real)
            except (OSError, ValueError):
                continue
            return tool_real, folder_real, pages
        return None

    def _resolve_safe_page_file(
        self,
        tool_name: str,
        rel_path: str,
        *,
        raw_url_path: str = "",
    ) -> tuple[Path, str, dict[str, Any], dict[str, Any] | None] | None:
        """Resolve a file inside an owning tool's declared pages folder with strict traversal & symlink checks."""
        if not rel_path or not isinstance(rel_path, str):
            return None
        if "%2f" in raw_url_path.lower() or "%5c" in raw_url_path.lower() or "\\" in rel_path:
            return None
        if rel_path.startswith("/") or ".." in rel_path.split("/"):
            return None
        parts = rel_path.split("/")
        if not parts or any(not _FILE_PART_RE.match(p) for p in parts):
            return None

        found = self._find_tool_pages_descriptor(tool_name)
        if found is None:
            return None
        _tool_real, folder_real, pages = found

        cur = folder_real
        for part in parts:
            cur = cur / part
            if cur.is_symlink():
                return None
        if not cur.is_file():
            return None
        try:
            file_real = cur.resolve(strict=True)
            file_real.relative_to(folder_real)
        except (OSError, ValueError):
            return None
        if file_real != cur:
            return None
        try:
            st = file_real.stat()
            if st.st_size > _MAX_PAGE_BYTES:
                return None
        except OSError:
            return None

        requested = "/".join(parts)
        screens = pages.get("screens") if isinstance(pages.get("screens"), dict) else {}
        screen_meta = screens.get(requested) if requested in screens and isinstance(screens[requested], dict) else None
        return file_real, requested, pages, screen_meta

    def load_approved_screen_files(self) -> list[dict[str, Any]]:
        """Read `approved-screen-files.json` freshly from disk on every check."""
        path = self.approved_screen_files_path
        if not path.is_file():
            return []
        try:
            raw = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return []
        entries = raw if isinstance(raw, list) else raw.get("approvals", []) if isinstance(raw, dict) else []
        out: list[dict[str, Any]] = []
        for entry in entries:
            if not isinstance(entry, dict):
                continue
            tool = _normalize_tool_id(str(entry.get("tool") or ""))
            rel = str(entry.get("path") or "").strip().lstrip("/")
            made_by = str(entry.get("made_by") or "").strip()
            sha = str(entry.get("sha256") or "")
            if not tool or not rel or not made_by or not _SHA256_LOWER_RE.match(sha):
                continue
            row: dict[str, Any] = {
                "tool": tool,
                "path": rel,
                "made_by": made_by,
                "sha256": sha,
            }
            if isinstance(entry.get("stylesheet"), str) and entry["stylesheet"].strip():
                row["stylesheet"] = entry["stylesheet"].strip()
            out.append(row)
        return out

    def accept_custom_screen(
        self,
        *,
        tool: str,
        path: str,
        made_by: str,
        sha256: str,
    ) -> dict[str, Any] | None:
        """Canonical Level-3 admission check: match `(tool, path, made_by, lowercase sha256)` against `approved-screen-files.json`."""
        norm_tool = _normalize_tool_id(tool)
        norm_path = str(path or "").strip().lstrip("/")
        norm_maker = str(made_by or "").strip()
        if not _SHA256_LOWER_RE.match(sha256):
            return None
        for entry in self.load_approved_screen_files():
            if (
                entry["tool"] == norm_tool
                and entry["path"] == norm_path
                and entry["made_by"] == norm_maker
                and hmac.compare_digest(entry["sha256"], sha256)
            ):
                return entry
        return None

    def _level3_csp_header(self, *, request_origin: str, stylesheet: str | None = None) -> str:
        """Strict separate-origin CSP for Level-3 custom HTML (`sandbox allow-scripts`, NEVER `allow-same-origin`)."""
        style_src = "'unsafe-inline'"
        if stylesheet and _is_valid_stylesheet_address(stylesheet):
            origin = request_origin.rstrip("/")
            style_src = f"'unsafe-inline' {origin}{stylesheet}"
        return (
            f"sandbox allow-scripts; default-src 'none'; script-src 'unsafe-inline'; "
            f"style-src {style_src}; img-src data:; base-uri 'none'; form-action 'none'; "
            f"frame-ancestors 'self'"
        )

    def _serve_level3_response(
        self,
        *,
        tool_name: str,
        rel_path: str,
        raw_url_path: str,
        request_origin: str,
    ) -> Response:
        resolved = self._resolve_safe_page_file(tool_name, rel_path, raw_url_path=raw_url_path)
        if resolved is None:
            return JSONResponse(
                {"ok": False, "error": "level3_screen_not_found_or_invalid_path"},
                status_code=404,
                headers={"cache-control": "no-store", "x-content-type-options": "nosniff"},
            )
        file_real, requested, _pages, screen_meta = resolved
        if file_real.suffix.lower() != ".html":
            return JSONResponse(
                {"ok": False, "error": "level3_requires_html_document"},
                status_code=403,
                headers={"cache-control": "no-store", "x-content-type-options": "nosniff"},
            )
        if not isinstance(screen_meta, dict) or screen_meta.get("level") != 3:
            return JSONResponse(
                {"ok": False, "error": "level3_not_declared_on_tool_card"},
                status_code=403,
                headers={"cache-control": "no-store", "x-content-type-options": "nosniff"},
            )
        made_by = str(screen_meta.get("made_by") or "").strip()
        if not made_by:
            return JSONResponse(
                {"ok": False, "error": "level3_missing_made_by"},
                status_code=403,
                headers={"cache-control": "no-store", "x-content-type-options": "nosniff"},
            )

        body = file_real.read_bytes()
        live_sha256 = hashlib.sha256(body).hexdigest()
        approval = self.accept_custom_screen(
            tool=f"tool:{tool_name}",
            path=requested,
            made_by=made_by,
            sha256=live_sha256,
        )
        if approval is None:
            return JSONResponse(
                {
                    "ok": False,
                    "error": "level3_sha256_mismatch_or_unapproved",
                    "tool": f"tool:{tool_name}",
                    "path": requested,
                    "made_by": made_by,
                    "sha256": live_sha256,
                },
                status_code=403,
                headers={"cache-control": "no-store", "x-content-type-options": "nosniff"},
            )

        stylesheet = approval.get("stylesheet")
        if stylesheet and not _is_valid_stylesheet_address(stylesheet):
            return JSONResponse(
                {"ok": False, "error": "level3_invalid_stylesheet_address"},
                status_code=403,
                headers={"cache-control": "no-store", "x-content-type-options": "nosniff"},
            )

        csp = self._level3_csp_header(request_origin=request_origin, stylesheet=stylesheet)
        headers = {
            "cache-control": "no-store",
            "content-security-policy": csp,
            "referrer-policy": "no-referrer",
            "x-content-type-options": "nosniff",
            "x-xdive-screen-level": "3",
            "x-xdive-screen-sha256": live_sha256,
        }
        if stylesheet:
            headers["x-xdive-screen-stylesheet"] = stylesheet
        return Response(content=body, media_type="text/html; charset=utf-8", headers=headers)

    # ---------------------------------------------------------------- Auto-approve rules & unified decisions

    def list_auto_approve_rules(self) -> list[dict[str, Any]]:
        path = self.auto_approve_rules_path
        if not path.is_file():
            return []
        try:
            raw = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return []
        if isinstance(raw, list):
            return [r for r in raw if isinstance(r, dict)]
        if isinstance(raw, dict) and isinstance(raw.get("rules"), list):
            return [r for r in raw["rules"] if isinstance(r, dict)]
        return []

    def record_auto_approve_rule(
        self,
        *,
        decision: dict[str, Any],
        choice: dict[str, Any],
        actor: str,
        modality: str,
    ) -> dict[str, Any]:
        """Persist a deterministic auto-approve rule row to `~/.xdive/auto-approve-rules.json`."""
        rules = self.list_auto_approve_rules()
        pattern = str(
            decision.get("rule_pattern")
            or (choice.get("metadata") or {}).get("rule_pattern")
            or decision.get("title")
            or decision.get("decision_id")
        ).strip()
        tool = str(decision.get("tool") or decision.get("made_by") or "proactive-next-step").strip()
        action_kind = str(decision.get("action_kind") or choice.get("kind") or "approve").strip()
        digest = hashlib.sha256(f"{tool}|{action_kind}|{pattern}".encode("utf-8")).hexdigest()[:12]
        rule_id = f"rule:{digest}"

        row = {
            "rule_id": rule_id,
            "pattern": pattern,
            "tool": tool,
            "action_kind": action_kind,
            "title": str(decision.get("title") or pattern),
            "source_decision_id": str(decision.get("decision_id") or ""),
            "approved_by": str(actor),
            "modality": str(modality),
            "enabled": True,
            "created_at": _now_iso(),
        }
        updated = [r for r in rules if r.get("rule_id") != rule_id]
        updated.append(row)

        path = self.auto_approve_rules_path
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_suffix(path.suffix + ".tmp")
        tmp.write_text(
            json.dumps({"version": 1, "rules": updated}, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )
        os.replace(tmp, path)
        return row

    def list_decisions(self) -> list[dict[str, Any]]:
        return [copy.deepcopy(d) for d in self._decisions.values()]

    def put_decision_card(
        self,
        *,
        decision_id: str | None = None,
        title: str = "Decision Required",
        summary: str = "",
        made_by: str = "actor:system",
        source_refs: list[dict[str, Any]] | None = None,
        choices: list[dict[str, Any]] | None = None,
        worker_id: str | None = None,
        rule_pattern: str | None = None,
        tool: str | None = None,
        action_kind: str | None = None,
        confidence: float | None = None,
        layer_path: str | None = None,
        x: float = 120.0,
        y: float = 120.0,
        width: float | None = 460.0,
        height: float | None = 340.0,
        item_id: str | None = None,
        metadata: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        """Place a canonical Level-2 A2UI v0.9 DecisionCard onto the screen-layer board."""
        dec_id = str(decision_id or f"decision:{uuid.uuid4().hex[:10]}")
        board_item_id = str(item_id or dec_id)
        open_choices = copy.deepcopy(choices) if isinstance(choices, list) and len(choices) > 0 else copy.deepcopy(DEFAULT_DECISION_CHOICES)
        refs = copy.deepcopy(source_refs) if isinstance(source_refs, list) else []

        decision: dict[str, Any] = {
            "decision_id": dec_id,
            "item_id": board_item_id,
            "title": str(title or "Decision Required"),
            "summary": str(summary or ""),
            "made_by": str(made_by or "actor:system"),
            "worker_id": str(worker_id) if worker_id else None,
            "rule_pattern": str(rule_pattern or title or dec_id),
            "tool": str(tool) if tool else None,
            "action_kind": str(action_kind) if action_kind else None,
            "confidence": float(confidence) if isinstance(confidence, (int, float)) else None,
            "source_refs": refs,
            "choices": open_choices,
            "status": "pending",
            "chosen_id": None,
            "responses": [],
            "metadata": copy.deepcopy(metadata) if isinstance(metadata, dict) else {},
            "created_at": _now_iso(),
        }
        messages = build_decision_a2ui_messages(decision)
        item = self._put_board_item(
            {
                "id": board_item_id,
                "kind": "screen",
                "title": decision["title"],
                "layer_path": layer_path or self._active_layer_path,
                "made_by": decision["made_by"],
                "x": x,
                "y": y,
                "width": width,
                "height": height,
                "data": {
                    "level": 2,
                    "card_type": "decision",
                    "decision_id": dec_id,
                    "summary": decision["summary"],
                    "worker_id": decision["worker_id"],
                    "rule_pattern": decision["rule_pattern"],
                    "tool": decision["tool"],
                    "action_kind": decision["action_kind"],
                    "source_refs": refs,
                    "choices": open_choices,
                    "status": "pending",
                    "chosen_id": None,
                    "responses": [],
                    "metadata": decision["metadata"],
                    "messages": messages,
                    "recipe": messages,
                },
            }
        )
        decision["item_id"] = item["id"]
        self._decisions[dec_id] = decision
        return {"decision": copy.deepcopy(decision), "item": item}

    def decision_respond(
        self,
        decision_id: str,
        choice_id: str,
        *,
        modality: str = "click",
        actor: str = "actor:local",
        metadata: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        """Modality-agnostic decision response handler (click, voice, gesture, keyboard — identical semantics)."""
        dec_id = str(decision_id or "").strip()
        cid = str(choice_id or "").strip()
        if not dec_id or dec_id not in self._decisions:
            # Also allow matching by prefixed board item_id (e.g. proactive:<sid>)
            alt = next(
                (d for d in self._decisions.values() if d.get("item_id") == dec_id),
                None,
            )
            if alt is None:
                raise KeyError(f"unknown decision: {dec_id or '(missing)'}")
            dec_id = alt["decision_id"]

        decision = self._decisions[dec_id]
        choices = decision.get("choices") or DEFAULT_DECISION_CHOICES
        choice = next(
            (c for c in choices if str(c.get("id") or "") == cid or str(c.get("kind") or "") == cid),
            None,
        )
        if choice is None:
            raise ValueError(f"unknown choice {cid!r} for decision {dec_id!r}")

        norm_modality = str(modality or "click").strip() or "click"
        norm_actor = str(actor or "actor:local").strip() or "actor:local"
        choice_kind = str(choice.get("kind") or choice.get("id") or cid).strip().lower()

        auto_rule: dict[str, Any] | None = None
        worker_jump: dict[str, Any] | None = None

        if choice_kind == "always_auto_run":
            auto_rule = self.record_auto_approve_rule(
                decision=decision,
                choice=choice,
                actor=norm_actor,
                modality=norm_modality,
            )
            decision["status"] = "approved"
            decision["chosen_id"] = str(choice["id"])
        elif choice_kind == "jump_to_worker":
            worker_jump = {
                "worker_id": decision.get("worker_id"),
                "decision_id": dec_id,
                "actor": norm_actor,
                "modality": norm_modality,
            }
            decision["status"] = "jumped"
            decision["chosen_id"] = str(choice["id"])
        elif choice_kind in ("approve", "approved"):
            decision["status"] = "approved"
            decision["chosen_id"] = str(choice["id"])
        elif choice_kind in ("dismiss", "dismissed", "reject", "rejected"):
            decision["status"] = "dismissed"
            decision["chosen_id"] = str(choice["id"])
        else:
            decision["status"] = str(choice["id"])
            decision["chosen_id"] = str(choice["id"])

        response_record = {
            "decision_id": dec_id,
            "choice_id": str(choice["id"]),
            "choice_kind": choice_kind,
            "choice_label": str(choice.get("label") or choice["id"]),
            "modality": norm_modality,
            "actor": norm_actor,
            "at": _now_iso(),
            "metadata": copy.deepcopy(metadata) if isinstance(metadata, dict) else {},
        }
        decision.setdefault("responses", []).append(response_record)

        # Refresh the canonical A2UI v0.9 messages on the board item
        messages = build_decision_a2ui_messages(decision)
        item_id = decision["item_id"]
        updated_item = None
        if self.board_store.get(item_id) is not None:
            updated_item = self.board_store.patch_data(
                item_id,
                {
                    "status": decision["status"],
                    "chosen_id": decision["chosen_id"],
                    "responses": copy.deepcopy(decision["responses"]),
                    "messages": messages,
                    "recipe": messages,
                },
                made_by=norm_actor,
            )
            if item_id in self._recipe_trees:
                # Keep version tree head aligned so A2UI renderer shows the updated state
                tree = self._recipe_trees[item_id]
                head_id = tree.get("headId")
                if isinstance(head_id, str) and isinstance(tree.get("versions", {}).get(head_id), dict):
                    tree["versions"][head_id]["recipe"] = copy.deepcopy(messages)
                    updated_item = self.board_store.patch_data(
                        item_id,
                        {"version_tree": copy.deepcopy(tree)},
                        made_by=norm_actor,
                    )
                    updated_item["version_tree"] = copy.deepcopy(tree)

        result = {
            "ok": True,
            "decision_id": dec_id,
            "choice_id": str(choice["id"]),
            "choice_kind": choice_kind,
            "status": decision["status"],
            "modality": norm_modality,
            "actor": norm_actor,
            "response": response_record,
            "decision": copy.deepcopy(decision),
            "auto_rule": auto_rule,
            "worker_jump": worker_jump,
            "item": updated_item,
        }
        if callable(self._on_decision_response):
            try:
                self._on_decision_response(result)
            except Exception:
                pass
        return result

    def sync_placed_item(self, placed: dict[str, Any]) -> dict[str, Any]:
        """Bridge a `drive-the-screen` `put` item or proactive card into `ScreenLayerBridge`."""
        item_id = str(placed.get("item_id") or placed.get("id") or f"item:{uuid.uuid4().hex[:10]}")
        raw_kind = str(placed.get("item_kind") or placed.get("kind") or "card").strip().lower()
        made_by = str(placed.get("made_by") or "actor:local")
        title = str(placed.get("title") or (placed.get("payload") or {}).get("title") or raw_kind.title())
        text = str(placed.get("text") or (placed.get("payload") or {}).get("text") or "")
        meta = placed.get("metadata") if isinstance(placed.get("metadata"), dict) else {}
        payload = placed.get("payload") if isinstance(placed.get("payload"), dict) else {}
        pos = placed.get("position") if isinstance(placed.get("position"), dict) else {}
        x = float(placed.get("x", pos.get("x", 120.0)))
        y = float(placed.get("y", pos.get("y", 120.0)))
        layer_path = str(placed.get("layer_path") or self._active_layer_path)
        lifecycle_meta: dict[str, Any] = {}
        for field_name in ("reason", "step_id", "job_id", "ttl_mode", "fade_policy"):
            val = placed.get(field_name)
            if val is None:
                val = meta.get(field_name)
            if val is None:
                val = payload.get(field_name)
            if val is not None:
                lifecycle_meta[field_name] = val

        # Explicit Level 1 or Level 3 screen item
        level = placed.get("level") or meta.get("level") or payload.get("level")
        if level == 1 or (isinstance(payload.get("tool"), str) and isinstance(payload.get("address"), str)):
            return self._put_board_item(
                {
                    "id": item_id,
                    "kind": "screen",
                    "title": title,
                    "made_by": made_by,
                    "layer_path": layer_path,
                    "x": x,
                    "y": y,
                    "data": {
                        "level": 1,
                        "tool": payload.get("tool") or meta.get("tool") or placed.get("tool"),
                        "address": payload.get("address") or meta.get("address") or placed.get("address"),
                        "answer": payload.get("answer") or meta.get("answer") or {},
                        "sharedStyles": payload.get("sharedStyles") or meta.get("sharedStyles") or [],
                    },
                }
            )

        if level == 3 or isinstance(payload.get("custom_path"), str) or isinstance(meta.get("custom_path"), str):
            return self._put_board_item(
                {
                    "id": item_id,
                    "kind": "screen",
                    "title": title,
                    "made_by": made_by,
                    "layer_path": layer_path,
                    "x": x,
                    "y": y,
                    "data": {
                        "level": 3,
                        "tool": payload.get("tool") or meta.get("tool") or placed.get("tool"),
                        "custom_path": payload.get("custom_path") or meta.get("custom_path") or placed.get("custom_path"),
                        "made_by": made_by,
                    },
                }
            )

        # Decision / proactive card -> canonical Level-2 A2UI v0.9 DecisionCard
        is_decision = (
            raw_kind in ("decision", "proactive")
            or bool(meta.get("suggestion_id") or payload.get("suggestion_id") or placed.get("decision_id"))
            or isinstance(placed.get("choices") or payload.get("choices") or meta.get("choices"), list)
            or item_id.startswith("proactive:")
        )
        if is_decision:
            dec_id = str(
                placed.get("decision_id")
                or meta.get("decision_id")
                or meta.get("suggestion_id")
                or payload.get("suggestion_id")
                or item_id
            )
            source_refs = (
                placed.get("source_refs")
                or payload.get("source_refs")
                or meta.get("source_refs")
                or []
            )
            choices = (
                placed.get("choices")
                or payload.get("choices")
                or meta.get("choices")
                or DEFAULT_DECISION_CHOICES
            )
            res = self.put_decision_card(
                decision_id=dec_id,
                item_id=item_id,
                title=title,
                summary=text,
                made_by=made_by,
                source_refs=source_refs if isinstance(source_refs, list) else [],
                choices=choices if isinstance(choices, list) else DEFAULT_DECISION_CHOICES,
                worker_id=meta.get("worker_id") or payload.get("worker_id") or placed.get("worker_id"),
                rule_pattern=meta.get("rule_pattern") or payload.get("rule_pattern") or title,
                tool=meta.get("tool") or payload.get("tool") or made_by,
                action_kind=meta.get("action_kind") or payload.get("action_kind") or "proactive_next_step",
                confidence=payload.get("confidence") if isinstance(payload.get("confidence"), (int, float)) else meta.get("confidence"),
                layer_path=layer_path,
                x=x,
                y=y,
                metadata=meta,
            )
            return res["item"]

        # Generic card / screen -> canonical Level-2 A2UI v0.9 Card
        if raw_kind in ("card", "screen"):
            messages = placed.get("messages") or payload.get("messages")
            if not _is_a2ui_v09(messages):
                surface_id = f"surface:{item_id}"
                messages = [
                    {"version": "v0.9", "createSurface": {"surfaceId": surface_id, "catalogId": XDIVE_A2UI_CATALOG_ID}},
                    {
                        "version": "v0.9",
                        "updateComponents": {
                            "surfaceId": surface_id,
                            "components": [
                                {"id": "root", "component": "Card", "title": title, "children": ["body"]},
                                {"id": "body", "component": "Text", "text": text or title},
                            ],
                        },
                    },
                ]
            return self._put_board_item(
                {
                    "id": item_id,
                    "kind": "screen",
                    "title": title,
                    "made_by": made_by,
                    "layer_path": layer_path,
                    "x": x,
                    "y": y,
                    **lifecycle_meta,
                    "data": {
                        "level": 2,
                        "messages": messages,
                        "recipe": messages,
                        "metadata": meta,
                    },
                }
            )

        # Native non-screen board item kinds (note, text, image, video, pdf, code, markdown, url)
        mapped_kind = "note" if raw_kind == "text" else raw_kind
        data_obj: dict[str, Any] = {**payload, **meta}
        if text and "text" not in data_obj:
            data_obj["text"] = text
        if placed.get("url") and "url" not in data_obj:
            data_obj["url"] = placed["url"]
        return self._put_board_item(
            {
                "id": item_id,
                "kind": mapped_kind,
                "title": title,
                "made_by": made_by,
                "layer_path": layer_path,
                "x": x,
                "y": y,
                **lifecycle_meta,
                "data": data_obj,
            }
        )

    # ---------------------------------------------------------------- state snapshot

    def list_layers(self) -> list[dict[str, Any]]:
        return [copy.deepcopy(row) for row in self._layers]

    def _ensure_layer(self, path: str, *, made_by: str = "actor:local", name: str | None = None) -> dict[str, Any]:
        norm = str(path or "/workspace/default").strip() or "/workspace/default"
        for row in self._layers:
            if row["path"] == norm:
                return row
        label = name or norm.rsplit("/", 1)[-1].replace("-", " ").title() or "Layer"
        row = {
            "path": norm,
            "name": label,
            "made_by": str(made_by),
            "visible": True,
            "locked": False,
            "opacity": 1.0,
        }
        self._layers.append(row)
        self._publish_layer_to_space(row)
        return row

    def _publish_layer_to_space(self, layer: dict[str, Any]) -> None:
        actor = str(layer.get("made_by") or "actor:local")
        try:
            self.space_store.grant(
                {"space_id": DEFAULT_SPACE_ID, "actor_id": actor, "role": "editor", "state": "active"}
            )
            space_layers.space_layer_publish(
                self.space_store,
                {
                    "space_id": DEFAULT_SPACE_ID,
                    "actor_id": actor,
                    "requester_actor_id": actor,
                    "item": {
                        "id": f"layer:{layer['path']}",
                        "space_id": DEFAULT_SPACE_ID,
                        "actor_id": actor,
                        "kind": "layer",
                        "x": 0.0,
                        "y": 0.0,
                        "payload": copy.deepcopy(layer),
                    },
                },
            )
        except Exception:
            pass

    def _enriched_items(self) -> list[dict[str, Any]]:
        out: list[dict[str, Any]] = []
        for item in self.board_store.list():
            row = copy.deepcopy(item)
            tree = self._recipe_trees.get(row["id"])
            if tree is not None:
                row["version_tree"] = copy.deepcopy(tree)
            out.append(row)
        return out

    def snapshot(self) -> dict[str, Any]:
        marks_snap = self.marks_store.snapshot()
        return {
            "operations": marks_snap["operations"],
            "marks": marks_snap["operations"],
            "styles": marks_snap["styles"],
            "tools": marks_snap["tools"],
            "items": self._enriched_items(),
            "links": self.board_store.list_links(),
            "comments_by_item": self.board_store.all_comments(),
            "item_kinds": copy.deepcopy(self.item_kinds),
            "layers": self.list_layers(),
            "activeLayerPath": self._active_layer_path,
            "active_layer": self._active_layer_path,
            "screen_recipes": copy.deepcopy(self._recipe_trees),
            "decisions": self.list_decisions(),
            "auto_approve_rules": self.list_auto_approve_rules(),
        }

    # ---------------------------------------------------------------- WebSocket fan-out

    async def broadcast(self, message: dict[str, Any], *, exclude: WebSocket | None = None) -> None:
        if not self._ws_clients:
            return
        text = json.dumps(message, separators=(",", ":"), ensure_ascii=False)
        dead: list[WebSocket] = []
        for ws in list(self._ws_clients):
            if ws is exclude:
                continue
            try:
                await ws.send_text(text)
            except Exception:
                dead.append(ws)
        for ws in dead:
            self._ws_clients.discard(ws)

    # ---------------------------------------------------------------- mark / act operations

    def apply_mark_payload(self, payload: dict[str, Any]) -> list[dict[str, Any]]:
        """Persist one or more mark operations (canonical, undo/clear/move, or legacy `lines`)."""
        created: list[dict[str, Any]] = []
        action = str(payload.get("action") or "").strip().lower()
        if action == "undo":
            op = self.marks_store.undo(
                target_address=payload.get("target_address"),
                layer_path=payload.get("layer_path"),
                made_by=payload.get("made_by"),
            )
            if op is not None:
                created.append(op)
            return created
        if action == "clear":
            op = self.marks_store.clear(
                target_address=payload.get("target_address"),
                layer_path=payload.get("layer_path"),
                made_by=payload.get("made_by"),
            )
            if op is not None:
                created.append(op)
            return created
        if action == "move" and payload.get("ref"):
            op = self.marks_store.move_mark(
                str(payload["ref"]),
                float(payload.get("dx", 0.0)),
                float(payload.get("dy", 0.0)),
                target=payload.get("target"),
                made_by=payload.get("made_by"),
                layer_path=payload.get("layer_path"),
            )
            created.append(op)
            return created

        lines = payload.get("lines")
        if isinstance(lines, list):
            return self.apply_act_draw_lines(
                lines,
                made_by=str(payload.get("made_by") or "actor:xdive"),
                layer_path=payload.get("layer_path") or self._active_layer_path,
                target=payload.get("target"),
            )

        raw_op = payload.get("operation") if isinstance(payload.get("operation"), dict) else payload
        if "body" in raw_op or "tool_ref" in raw_op:
            op_id = raw_op.get("id")
            if op_id and any(o.get("id") == op_id for o in self.marks_store.list_operations()):
                existing = next(o for o in self.marks_store.list_operations() if o.get("id") == op_id)
                return [existing]
            if raw_op.get("layer_path"):
                self._ensure_layer(str(raw_op["layer_path"]), made_by=str(raw_op.get("made_by") or "actor:local"))
            created.append(self.marks_store.append_operation(raw_op))
        else:
            op = self.marks_store.append_legacy_mark(raw_op, target=payload.get("target"))
            created.append(op)
        return created

    def apply_act_draw_lines(
        self,
        lines: list[str],
        *,
        made_by: str = "actor:xdive",
        layer_path: str | None = None,
        target: dict[str, Any] | None = None,
    ) -> list[dict[str, Any]]:
        """Convert control-socket/session `act` draw lines via `legacy_mark_to_operation` into `AddressedMarksStore`."""
        layer = layer_path or self._active_layer_path
        ops: list[dict[str, Any]] = []
        for raw_line in lines:
            text = str(raw_line or "").strip()
            if not text:
                continue
            verb = text.split(None, 1)[0].lower()
            if verb == "clear":
                cleared = self.marks_store.clear(
                    target_address=(target or {}).get("address") if isinstance(target, dict) else None,
                    layer_path=None,
                    made_by=made_by,
                )
                if cleared is not None:
                    ops.append(cleared)
                continue
            if verb == "undo":
                undone = self.marks_store.undo(made_by=made_by)
                if undone is not None:
                    ops.append(undone)
                continue
            op = marks_adapter.command_to_operation(
                text,
                made_by=made_by,
                layer_path=layer,
                target=target,
                tools=self.marks_store.list_tools(),
            )
            saved = self.marks_store.append_operation(op)
            ops.append(saved)
        return ops

    async def apply_act_draw_lines_and_broadcast(
        self,
        lines: list[str],
        *,
        made_by: str = "actor:xdive",
        layer_path: str | None = None,
        target: dict[str, Any] | None = None,
    ) -> list[dict[str, Any]]:
        ops = self.apply_act_draw_lines(lines, made_by=made_by, layer_path=layer_path, target=target)
        for op in ops:
            await self.broadcast({"type": "mark:operation", "operation": op})
        return ops

    # ---------------------------------------------------------------- board items

    @staticmethod
    def _is_level2_screen_data(data: dict[str, Any]) -> bool:
        explicit = data.get("level")
        if explicit in (1, 3):
            return False
        if isinstance(data.get("level3_url"), str) or isinstance(data.get("custom_path"), str):
            return False
        if isinstance(data.get("tool"), str) and isinstance(data.get("address"), str):
            return False
        return True

    def _put_board_item(self, raw: dict[str, Any]) -> dict[str, Any]:
        layer = str(raw.get("layer_path") or self._active_layer_path)
        made_by = str(raw.get("made_by") or "actor:local")
        self._ensure_layer(layer, made_by=made_by)
        data = copy.deepcopy(raw.get("data") if isinstance(raw.get("data"), dict) else {})
        version_tree = raw.get("version_tree")
        if isinstance(version_tree, dict):
            data["version_tree"] = copy.deepcopy(version_tree)
        item = self.board_store.put(
            kind=str(raw.get("kind") or "url"),
            x=float(raw.get("x", 120.0)),
            y=float(raw.get("y", 120.0)),
            width=float(raw["width"]) if raw.get("width") is not None else None,
            height=float(raw["height"]) if raw.get("height") is not None else None,
            data=data,
            title=raw.get("title"),
            layer_path=layer,
            made_by=made_by,
            item_id=raw.get("id"),
            reason=raw.get("reason") if raw.get("reason") is not None else data.get("reason"),
            step_id=raw.get("step_id") if raw.get("step_id") is not None else data.get("step_id"),
            job_id=raw.get("job_id") if raw.get("job_id") is not None else data.get("job_id"),
            ttl_mode=raw.get("ttl_mode") if raw.get("ttl_mode") is not None else data.get("ttl_mode"),
            fade_policy=raw.get("fade_policy") if raw.get("fade_policy") is not None else data.get("fade_policy"),
        )
        if isinstance(version_tree, dict):
            self._recipe_trees[item["id"]] = copy.deepcopy(version_tree)
            item["version_tree"] = copy.deepcopy(version_tree)
        elif item.get("supports_improve") and self._is_level2_screen_data(data):
            raw_recipe = data.get("messages") if _is_a2ui_v09(data.get("messages")) else data.get("recipe")
            if isinstance(raw_recipe, (dict, list)):
                base_recipe: Any = raw_recipe
            else:
                base_recipe = {"title": item["title"], "nodes": []}
            created = _run_recipe_versions("create", None, {"recipe": base_recipe, "actor": made_by, "note": "initial"})
            self._recipe_trees[item["id"]] = created["tree"]
            self.board_store.patch_data(
                item["id"],
                {"recipe": base_recipe, "version_tree": created["tree"]},
                made_by=made_by,
            )
            item = self.board_store.get(item["id"])
            item["version_tree"] = copy.deepcopy(created["tree"])
        return item

    # ---------------------------------------------------------------- screen recipe patch / revert

    def patch_screen_item(
        self,
        *,
        item_id: str,
        ops: list[dict[str, Any]],
        actor: str = "actor:local",
        parent_version_id: str | None = None,
        note: str = "",
    ) -> dict[str, Any]:
        item = self.board_store.get(item_id)
        if item is None:
            raise KeyError(f"unknown board item: {item_id}")
        tree = self._recipe_trees.get(item_id)
        if tree is None:
            data = item.get("data") or {}
            base_recipe = data.get("messages") if _is_a2ui_v09(data.get("messages")) else data.get("recipe")
            if not isinstance(base_recipe, (dict, list)):
                base_recipe = {"title": item.get("title") or "Screen", "nodes": []}
            tree = _run_recipe_versions("create", None, {"recipe": base_recipe, "actor": actor, "note": "initial"})["tree"]
        res = _run_recipe_versions(
            "patch",
            tree,
            {
                "parent_version_id": parent_version_id or tree["headId"],
                "actor": actor,
                "ops": ops,
                "note": note,
            },
        )
        self._recipe_trees[item_id] = res["tree"]
        patch_payload: dict[str, Any] = {"recipe": res["version"]["recipe"], "version_tree": res["tree"]}
        if _is_a2ui_v09(res["version"]["recipe"]):
            patch_payload["messages"] = res["version"]["recipe"]
        updated = self.board_store.patch_data(item_id, patch_payload, made_by=actor)
        updated["version_tree"] = copy.deepcopy(res["tree"])
        return {"item": updated, "version": res["version"], "version_tree": res["tree"]}

    def revert_screen_item(
        self,
        *,
        item_id: str,
        target_version_id: str,
        actor: str = "actor:local",
        note: str = "",
    ) -> dict[str, Any]:
        item = self.board_store.get(item_id)
        if item is None:
            raise KeyError(f"unknown board item: {item_id}")
        tree = self._recipe_trees.get(item_id)
        if tree is None:
            raise ValueError(f"item {item_id} has no recipe version tree")
        res = _run_recipe_versions(
            "revert",
            tree,
            {"target_version_id": target_version_id, "actor": actor, "note": note},
        )
        self._recipe_trees[item_id] = res["tree"]
        patch_payload: dict[str, Any] = {"recipe": res["version"]["recipe"], "version_tree": res["tree"]}
        if _is_a2ui_v09(res["version"]["recipe"]):
            patch_payload["messages"] = res["version"]["recipe"]
        updated = self.board_store.patch_data(item_id, patch_payload, made_by=actor)
        updated["version_tree"] = copy.deepcopy(res["tree"])
        return {"item": updated, "version": res["version"], "version_tree": res["tree"]}

    # ---------------------------------------------------------------- HTTP + WS Starlette app

    def _serve_built(self, filename: str, content_type: str) -> Response:
        path = self._built_dir / filename
        if not path.is_file():
            return JSONResponse({"ok": False, "error": f"missing built asset: {filename}"}, status_code=404)
        return Response(content=path.read_bytes(), media_type=content_type)

    def _build_app(self) -> Starlette:
        async def get_index(_req: Request) -> Response:
            return self._serve_built("screen-layer-host.html", "text/html; charset=utf-8")

        async def get_js(_req: Request) -> Response:
            return self._serve_built("screen-layer-host.js", "application/javascript; charset=utf-8")

        async def get_css(_req: Request) -> Response:
            return self._serve_built("screen-layer-host.css", "text/css; charset=utf-8")

        async def get_tool_page(req: Request) -> Response:
            """Serve Level 1 (& Level 2 saved JSON) files from `/pages/tool:<name>/<path>`."""
            tool_name = str(req.path_params.get("tool_name") or "")
            rel_path = str(req.path_params.get("rel_path") or "")
            raw_path = req.scope.get("raw_path", b"").decode("latin-1", errors="ignore")
            resolved = self._resolve_safe_page_file(tool_name, rel_path, raw_url_path=raw_path)
            if resolved is None:
                return Response(
                    "This tool has no screen at that address.",
                    status_code=404,
                    media_type="text/plain; charset=utf-8",
                    headers=_PAGE_SECURITY_HEADERS,
                )
            file_real, requested, _pages, screen_meta = resolved
            if requested.endswith(".custom.html") and (not isinstance(screen_meta, dict) or screen_meta.get("level") != 3):
                return Response(
                    "This tool has no screen at that address.",
                    status_code=404,
                    media_type="text/plain; charset=utf-8",
                    headers=_PAGE_SECURITY_HEADERS,
                )
            if isinstance(screen_meta, dict) and screen_meta.get("level") == 3:
                return self._serve_level3_response(
                    tool_name=tool_name,
                    rel_path=requested,
                    raw_url_path=raw_path,
                    request_origin=str(req.base_url),
                )
            content_type = _CONTENT_TYPES.get(file_real.suffix.lower())
            if not content_type:
                return Response(
                    "This tool has no screen at that address.",
                    status_code=404,
                    media_type="text/plain; charset=utf-8",
                    headers=_PAGE_SECURITY_HEADERS,
                )
            body = file_real.read_bytes()
            if isinstance(screen_meta, dict) and screen_meta.get("level") == 2 and content_type == "application/json":
                try:
                    parsed = json.loads(body.decode("utf-8"))
                except Exception:
                    return Response(
                        "This tool has no screen at that address.",
                        status_code=404,
                        media_type="text/plain; charset=utf-8",
                        headers=_PAGE_SECURITY_HEADERS,
                    )
                if not _is_a2ui_v09(parsed):
                    return Response(
                        "This tool has no screen at that address.",
                        status_code=404,
                        media_type="text/plain; charset=utf-8",
                        headers=_PAGE_SECURITY_HEADERS,
                    )
            return Response(content=body, media_type=content_type, headers=_PAGE_SECURITY_HEADERS)

        async def get_level3_page(req: Request) -> Response:
            """Serve Level 3 reviewed custom HTML at `/pages/level3/<tool>/<path>` with per-load SHA-256 check."""
            raw_tool = str(req.path_params.get("tool_name") or "")
            tool_name = raw_tool[5:] if raw_tool.startswith("tool:") else raw_tool
            rel_path = str(req.path_params.get("rel_path") or "")
            raw_path = req.scope.get("raw_path", b"").decode("latin-1", errors="ignore")
            return self._serve_level3_response(
                tool_name=tool_name,
                rel_path=rel_path,
                raw_url_path=raw_path,
                request_origin=str(req.base_url),
            )

        async def get_state(_req: Request) -> Response:
            return JSONResponse(self.snapshot())

        async def handle_decisions(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse(
                    {
                        "ok": True,
                        "decisions": self.list_decisions(),
                        "auto_approve_rules": self.list_auto_approve_rules(),
                    }
                )
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "decision payload must be an object"}, status_code=400)
            try:
                created = self.put_decision_card(
                    decision_id=body.get("decision_id"),
                    title=str(body.get("title") or "Decision Required"),
                    summary=str(body.get("summary") or body.get("text") or ""),
                    made_by=str(body.get("made_by") or "actor:system"),
                    source_refs=body.get("source_refs"),
                    choices=body.get("choices"),
                    worker_id=body.get("worker_id"),
                    rule_pattern=body.get("rule_pattern"),
                    tool=body.get("tool"),
                    action_kind=body.get("action_kind"),
                    confidence=body.get("confidence"),
                    layer_path=body.get("layer_path"),
                    x=float(body.get("x", 120.0)),
                    y=float(body.get("y", 120.0)),
                    width=float(body["width"]) if body.get("width") is not None else 460.0,
                    height=float(body["height"]) if body.get("height") is not None else 340.0,
                    item_id=body.get("item_id"),
                    metadata=body.get("metadata"),
                )
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            await self.broadcast({"type": "item:put", "item": created["item"]})
            await self.broadcast({"type": "decision:put", "decision": created["decision"], "item": created["item"]})
            return JSONResponse({"ok": True, **created})

        async def post_decision_respond(req: Request) -> Response:
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "decision response must be an object"}, status_code=400)
            try:
                res = self.decision_respond(
                    str(body.get("decision_id") or ""),
                    str(body.get("choice_id") or ""),
                    modality=str(body.get("modality") or "click"),
                    actor=str(body.get("actor") or "actor:local"),
                    metadata=body.get("metadata") if isinstance(body.get("metadata"), dict) else None,
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            if res.get("item") is not None:
                await self.broadcast({"type": "item:put", "item": res["item"]})
            await self.broadcast(
                {
                    "type": "decision:resolved",
                    "decision_id": res["decision_id"],
                    "choice_id": res["choice_id"],
                    "status": res["status"],
                    "modality": res["modality"],
                    "actor": res["actor"],
                    "auto_rule": res["auto_rule"],
                    "worker_jump": res["worker_jump"],
                }
            )
            return JSONResponse(res)

        async def get_auto_approve_rules(_req: Request) -> Response:
            return JSONResponse({"ok": True, "rules": self.list_auto_approve_rules()})

        async def post_marks(req: Request) -> Response:
            body = await req.json()
            try:
                ops = self.apply_mark_payload(body if isinstance(body, dict) else {})
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            for op in ops:
                await self.broadcast({"type": "mark:operation", "operation": op})
            return JSONResponse({"ok": True, "operations": ops, "operation": ops[-1] if ops else None})

        async def post_styles(req: Request) -> Response:
            body = await req.json()
            raw = body.get("style") if isinstance(body, dict) and isinstance(body.get("style"), dict) else body
            if not isinstance(raw, dict):
                return JSONResponse({"ok": False, "error": "style must be an object"}, status_code=400)
            saved = self.marks_store.record_style(raw)
            await self.broadcast({"type": "mark:style", "style": saved})
            return JSONResponse({"ok": True, "style": saved})

        async def post_tools(req: Request) -> Response:
            body = await req.json()
            raw = body.get("tool") if isinstance(body, dict) and isinstance(body.get("tool"), dict) else body
            if not isinstance(raw, dict):
                return JSONResponse({"ok": False, "error": "tool must be an object"}, status_code=400)
            saved = self.marks_store.record_tool(raw)
            await self.broadcast({"type": "mark:tool", "tool": saved})
            return JSONResponse({"ok": True, "tool": saved})

        async def handle_items(req: Request) -> Response:
            if req.method == "GET":
                layer = req.query_params.get("layer_path")
                items = [it for it in self._enriched_items() if not layer or it.get("layer_path") == layer]
                return JSONResponse({"ok": True, "items": items, "item_kinds": self.item_kinds})
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "item payload must be an object"}, status_code=400)
            action = str(body.get("action") or ("remove" if req.method == "DELETE" else "put")).strip().lower()
            try:
                if action == "put":
                    raw_item = body.get("item") if isinstance(body.get("item"), dict) else body
                    item = self._put_board_item(raw_item)
                    await self.broadcast({"type": "item:put", "item": item})
                    return JSONResponse({"ok": True, "item": item})
                if action == "move":
                    item = self.board_store.move(
                        str(body["id"]),
                        float(body["x"]),
                        float(body["y"]),
                        made_by=body.get("made_by"),
                    )
                    if item["id"] in self._recipe_trees:
                        item["version_tree"] = copy.deepcopy(self._recipe_trees[item["id"]])
                    await self.broadcast({"type": "item:put", "item": item})
                    return JSONResponse({"ok": True, "item": item})
                if action == "resize":
                    item = self.board_store.resize(
                        str(body["id"]),
                        float(body["width"]),
                        float(body["height"]),
                        made_by=body.get("made_by"),
                    )
                    if item["id"] in self._recipe_trees:
                        item["version_tree"] = copy.deepcopy(self._recipe_trees[item["id"]])
                    await self.broadcast({"type": "item:put", "item": item})
                    return JSONResponse({"ok": True, "item": item})
                if action == "select":
                    items = self.board_store.select(list(body.get("selected_ids") or []), made_by=body.get("made_by"))
                    return JSONResponse({"ok": True, "items": items})
                if action == "remove":
                    item_id = str(body["id"])
                    removed = self.board_store.remove(item_id, made_by=body.get("made_by"))
                    self._recipe_trees.pop(item_id, None)
                    await self.broadcast({"type": "item:remove", "id": item_id})
                    return JSONResponse({"ok": True, "removed": removed, "id": item_id})
                return JSONResponse({"ok": False, "error": f"unknown item action: {action}"}, status_code=400)
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)

        async def handle_links(req: Request) -> Response:
            if req.method == "GET":
                item_filter = req.query_params.get("item_id")
                return JSONResponse({"ok": True, "links": self.board_store.list_links(item_id=item_filter)})
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "link payload must be an object"}, status_code=400)
            if req.method == "DELETE":
                link_id = str(body.get("id") or body.get("link_id") or "").strip()
                removed = self.board_store.unlink_items(link_id, made_by=body.get("made_by"))
                if not removed:
                    return JSONResponse({"ok": False, "error": f"unknown link: {link_id}"}, status_code=404)
                await self.broadcast({"type": "link:deleted", "id": link_id})
                return JSONResponse({"ok": True, "removed": True, "id": link_id})
            try:
                link = self.board_store.link_items(
                    str(body.get("from_id") or ""),
                    str(body.get("to_id") or ""),
                    label=str(body.get("label") or ""),
                    made_by=str(body.get("made_by") or "actor:local"),
                    link_id=body.get("id"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            await self.broadcast({"type": "link:created", "link": link})
            return JSONResponse({"ok": True, "link": link})

        async def delete_link_by_id(req: Request) -> Response:
            link_id = urllib.parse.unquote(req.path_params["link_id"])
            removed = self.board_store.unlink_items(link_id)
            if not removed:
                return JSONResponse({"ok": False, "error": f"unknown link: {link_id}"}, status_code=404)
            await self.broadcast({"type": "link:deleted", "id": link_id})
            return JSONResponse({"ok": True, "removed": True, "id": link_id})

        async def handle_item_comments(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            if self.board_store.get(item_id) is None:
                return JSONResponse({"ok": False, "error": f"unknown item: {item_id}"}, status_code=404)
            if req.method == "GET":
                return JSONResponse(
                    {"ok": True, "item_id": item_id, "comments": self.board_store.list_comments(item_id)}
                )
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "comment payload must be an object"}, status_code=400)
            try:
                comment = self.board_store.add_comment(
                    item_id,
                    str(body.get("text") or ""),
                    made_by=str(body.get("made_by") or "actor:local"),
                    parent_comment_id=body.get("parent_comment_id"),
                    comment_id=body.get("id"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            await self.broadcast({"type": "comment:added", "item_id": item_id, "comment": comment})
            return JSONResponse({"ok": True, "comment": comment, "comments": self.board_store.list_comments(item_id)})

        async def get_item_why(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            item = self.board_store.get(item_id)
            if item is None:
                return JSONResponse({"ok": False, "error": f"unknown item: {item_id}"}, status_code=404)
            question = str(req.query_params.get("question") or "why did you put this here?")
            rows: list[dict[str, Any]] = []
            if self._step_rows_provider is not None:
                try:
                    provided = self._step_rows_provider()
                    if isinstance(provided, list):
                        rows = provided
                except Exception:
                    rows = []
            ans = _room_ask_mod.answer(question, rows, item=item)
            return JSONResponse({"ok": True, "item_id": item_id, **ans})

        async def post_job_finish(req: Request) -> Response:
            job_id = urllib.parse.unquote(req.path_params["job_id"])
            made_by = "actor:system"
            try:
                raw_body = await req.body()
                if raw_body:
                    parsed = json.loads(raw_body.decode("utf-8"))
                    if isinstance(parsed, dict) and parsed.get("made_by"):
                        made_by = str(parsed["made_by"])
            except Exception:
                pass
            removed_ids = self.board_store.expire_job(job_id, made_by=made_by)
            for rid in removed_ids:
                self._recipe_trees.pop(rid, None)
                await self.broadcast({"type": "item:remove", "id": rid})
            await self.broadcast({"type": "job:finished", "job_id": job_id, "removed_ids": removed_ids})
            return JSONResponse({"ok": True, "job_id": job_id, "removed_ids": removed_ids, "count": len(removed_ids)})

        async def handle_item_by_id(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            if req.method == "DELETE":
                removed = self.board_store.remove(item_id)
                self._recipe_trees.pop(item_id, None)
                if not removed:
                    return JSONResponse({"ok": False, "error": f"unknown item: {item_id}"}, status_code=404)
                await self.broadcast({"type": "item:remove", "id": item_id})
                return JSONResponse({"ok": True, "removed": True, "id": item_id})
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "patch payload must be an object"}, status_code=400)
            try:
                item = self.board_store.get(item_id)
                if item is None:
                    return JSONResponse({"ok": False, "error": f"unknown item: {item_id}"}, status_code=404)
                if "x" in body and "y" in body:
                    item = self.board_store.move(item_id, float(body["x"]), float(body["y"]), made_by=body.get("made_by"))
                if "width" in body and "height" in body:
                    item = self.board_store.resize(
                        item_id, float(body["width"]), float(body["height"]), made_by=body.get("made_by")
                    )
                if "data" in body:
                    item = self.board_store.patch_data(item_id, body["data"], made_by=body.get("made_by"))
                if item_id in self._recipe_trees:
                    item["version_tree"] = copy.deepcopy(self._recipe_trees[item_id])
                await self.broadcast({"type": "item:put", "item": item})
                return JSONResponse({"ok": True, "item": item})
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)

        async def handle_layers(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse(
                    {
                        "ok": True,
                        "layers": self.list_layers(),
                        "activeLayerPath": self._active_layer_path,
                        "active_layer": self._active_layer_path,
                    }
                )
            body = await req.json() if req.method in ("POST", "PATCH", "DELETE") else {}
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "layer payload must be an object"}, status_code=400)
            action = str(
                body.get("action")
                or ("delete" if req.method == "DELETE" else "update" if req.method == "PATCH" else "create")
            ).strip().lower()
            if action == "toggle":
                path = str(body.get("path") or self._active_layer_path)
                for row in self._layers:
                    if row["path"] == path:
                        row["visible"] = not bool(row.get("visible", True))
                        self._publish_layer_to_space(row)
            elif action == "activate":
                path = str(body.get("path") or self._active_layer_path)
                self._ensure_layer(path, made_by=str(body.get("made_by") or "actor:local"))
                self._active_layer_path = path
            elif action in ("delete", "remove"):
                path = str(body.get("path") or "")
                self._layers = [row for row in self._layers if row["path"] != path]
                if not self._layers:
                    self._ensure_layer("/workspace/default")
                if self._active_layer_path == path:
                    self._active_layer_path = self._layers[0]["path"]
            elif action == "update":
                path = str(body.get("path") or self._active_layer_path)
                row = self._ensure_layer(path, made_by=str(body.get("made_by") or "actor:local"))
                for key in ("name", "visible", "locked", "opacity"):
                    if key in body:
                        row[key] = body[key]
                self._publish_layer_to_space(row)
            else:
                raw_layer = body.get("layer") if isinstance(body.get("layer"), dict) else body
                path = str(raw_layer.get("path") or "").strip()
                if not path:
                    name = str(raw_layer.get("name") or "Layer").strip()
                    slug = "".join(ch if ch.isalnum() or ch in "-_" else "-" for ch in name.lower()).strip("-") or "layer"
                    path = f"/workspace/{slug}"
                row = self._ensure_layer(
                    path,
                    made_by=str(raw_layer.get("made_by") or "actor:local"),
                    name=raw_layer.get("name"),
                )
                for key in ("visible", "locked", "opacity"):
                    if key in raw_layer:
                        row[key] = raw_layer[key]
                if body.get("activate", True):
                    self._active_layer_path = row["path"]
                self._publish_layer_to_space(row)

            layers_now = self.list_layers()
            await self.broadcast(
                {"type": "layers", "layers": layers_now, "activeLayerPath": self._active_layer_path}
            )
            return JSONResponse(
                {
                    "ok": True,
                    "layers": layers_now,
                    "activeLayerPath": self._active_layer_path,
                    "active_layer": self._active_layer_path,
                }
            )

        async def post_screens_patch(req: Request) -> Response:
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "patch body must be an object"}, status_code=400)
            try:
                res = self.patch_screen_item(
                    item_id=str(body["item_id"]),
                    ops=list(body.get("ops") or []),
                    actor=str(body.get("actor") or "actor:local"),
                    parent_version_id=body.get("parent_version_id"),
                    note=str(body.get("note") or ""),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            await self.broadcast(
                {
                    "type": "screen:patch",
                    "item_id": res["item"]["id"],
                    "version": res["version"],
                    "version_tree": res["version_tree"],
                }
            )
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse({"ok": True, **res})

        async def post_screens_revert(req: Request) -> Response:
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "revert body must be an object"}, status_code=400)
            try:
                res = self.revert_screen_item(
                    item_id=str(body["item_id"]),
                    target_version_id=str(body["target_version_id"]),
                    actor=str(body.get("actor") or "actor:local"),
                    note=str(body.get("note") or ""),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            await self.broadcast(
                {
                    "type": "screen:revert",
                    "item_id": res["item"]["id"],
                    "version": res["version"],
                    "version_tree": res["version_tree"],
                }
            )
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse({"ok": True, **res})

        async def ws_endpoint(ws: WebSocket) -> None:
            await ws.accept()
            self._ws_clients.add(ws)
            try:
                await ws.send_text(json.dumps({"type": "state", "state": self.snapshot()}, separators=(",", ":")))
                while True:
                    raw = await ws.receive_text()
                    try:
                        msg = json.loads(raw)
                    except json.JSONDecodeError:
                        continue
                    if not isinstance(msg, dict):
                        continue
                    mtype = str(msg.get("type") or "")
                    if mtype == "mark:operation" and isinstance(msg.get("operation"), dict):
                        ops = self.apply_mark_payload({"operation": msg["operation"]})
                        for op in ops:
                            await self.broadcast({"type": "mark:operation", "operation": op}, exclude=ws)
                    elif mtype == "mark:style" and isinstance(msg.get("style"), dict):
                        saved = self.marks_store.record_style(msg["style"])
                        await self.broadcast({"type": "mark:style", "style": saved}, exclude=ws)
                    elif mtype == "mark:tool" and isinstance(msg.get("tool"), dict):
                        saved = self.marks_store.record_tool(msg["tool"])
                        await self.broadcast({"type": "mark:tool", "tool": saved}, exclude=ws)
                    elif mtype == "item:put" and isinstance(msg.get("item"), dict):
                        item = self._put_board_item(msg["item"])
                        await self.broadcast({"type": "item:put", "item": item}, exclude=ws)
                    elif mtype == "item:remove" and isinstance(msg.get("id"), str):
                        self.board_store.remove(msg["id"])
                        self._recipe_trees.pop(msg["id"], None)
                        await self.broadcast({"type": "item:remove", "id": msg["id"]}, exclude=ws)
                    elif mtype == "decision:respond" and isinstance(msg.get("decision_id"), str) and isinstance(msg.get("choice_id"), str):
                        try:
                            res = self.decision_respond(
                                msg["decision_id"],
                                msg["choice_id"],
                                modality=str(msg.get("modality") or "click"),
                                actor=str(msg.get("actor") or "actor:local"),
                            )
                            if res.get("item") is not None:
                                await self.broadcast({"type": "item:put", "item": res["item"]})
                            await self.broadcast(
                                {
                                    "type": "decision:resolved",
                                    "decision_id": res["decision_id"],
                                    "choice_id": res["choice_id"],
                                    "status": res["status"],
                                    "modality": res["modality"],
                                    "actor": res["actor"],
                                    "auto_rule": res["auto_rule"],
                                    "worker_jump": res["worker_jump"],
                                }
                            )
                        except Exception:
                            pass
                    elif mtype in ("interactive", "screen:improve", "screen:action"):
                        await self.broadcast(msg, exclude=ws)
            except WebSocketDisconnect:
                pass
            finally:
                self._ws_clients.discard(ws)

        return Starlette(
            routes=[
                Route("/", get_index, methods=["GET"]),
                Route("/screen-layer-host.html", get_index, methods=["GET"]),
                Route("/screen-layer-host.js", get_js, methods=["GET"]),
                Route("/screen-layer-host.css", get_css, methods=["GET"]),
                Route("/pages/tool:{tool_name}/{rel_path:path}", get_tool_page, methods=["GET"]),
                Route("/pages/level3/{tool_name}/{rel_path:path}", get_level3_page, methods=["GET"]),
                Route("/api/state", get_state, methods=["GET"]),
                Route("/api/decisions", handle_decisions, methods=["GET", "POST"]),
                Route("/api/decisions/respond", post_decision_respond, methods=["POST"]),
                Route("/api/auto-approve-rules", get_auto_approve_rules, methods=["GET"]),
                Route("/api/marks", post_marks, methods=["POST"]),
                Route("/api/styles", post_styles, methods=["POST"]),
                Route("/api/tools", post_tools, methods=["POST"]),
                Route("/api/links", handle_links, methods=["GET", "POST", "DELETE"]),
                Route("/api/links/{link_id}", delete_link_by_id, methods=["DELETE"]),
                Route("/api/items", handle_items, methods=["GET", "POST", "DELETE"]),
                Route("/api/items/{item_id}/comments", handle_item_comments, methods=["GET", "POST"]),
                Route("/api/items/{item_id}/why", get_item_why, methods=["GET"]),
                Route("/api/items/{item_id:path}", handle_item_by_id, methods=["PATCH", "DELETE"]),
                Route("/api/jobs/{job_id}/finish", post_job_finish, methods=["POST"]),
                Route("/api/layers", handle_layers, methods=["GET", "POST", "PATCH", "DELETE"]),
                Route("/api/screens/patch", post_screens_patch, methods=["POST"]),
                Route("/api/screens/revert", post_screens_revert, methods=["POST"]),
                WebSocketRoute("/ws", ws_endpoint),
            ]
        )

    # ---------------------------------------------------------------- lifecycle

    async def start(self) -> str:
        """Start the loopback HTTP+WebSocket server on this event loop and publish its URL."""
        if self._server_task is not None and not self._server_task.done():
            return self.url
        self.port = _pick_free_port(self.host, self.preferred_port)
        config = uvicorn.Config(
            self.app,
            host=self.host,
            port=self.port,
            log_level="warning",
            access_log=False,
            ws="websockets-sansio",
        )
        self._server = uvicorn.Server(config)
        self._server.install_signal_handlers = lambda: None  # type: ignore[method-assign]
        self._server_task = asyncio.create_task(self._server.serve())

        for _ in range(100):
            if self._server.started:
                break
            if self._server_task.done():
                exc = self._server_task.exception()
                raise RuntimeError(f"screen-layer bridge failed to start: {exc}")
            await asyncio.sleep(0.02)

        if self.write_url_file:
            self.url_file.parent.mkdir(parents=True, exist_ok=True)
            self.url_file.write_text(self.url + "\n", encoding="utf-8")
        return self.url

    async def stop(self) -> None:
        if self._server is not None:
            self._server.should_exit = True
        if self._server_task is not None:
            try:
                async with asyncio.timeout(3.0):
                    await self._server_task
            except Exception:
                self._server_task.cancel()
            self._server_task = None
        self._server = None
        if self.write_url_file:
            try:
                if self.url_file.is_file():
                    self.url_file.unlink()
            except OSError:
                pass
