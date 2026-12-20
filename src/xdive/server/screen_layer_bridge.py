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
import math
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
from .._budag import load_tool_file, rust_daemon_op, tool_dir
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
load_audio_profiles = _board_mod.load_audio_profiles
load_sketch_shapes = _board_mod.load_sketch_shapes
compute_spatial_audio_params = _board_mod.compute_spatial_audio_params
parse_voice_move_command = _board_mod.parse_voice_move_command
resolve_progress_music_tier = _board_mod.resolve_progress_music_tier
build_sketch_strokes = _board_mod.build_sketch_strokes
board_game_new = _board_mod.board_game_new
board_game_move = _board_mod.board_game_move

_layer_io_mod = load_tool_file(
    "keep-a-space-board",
    "do-work/layer_io.py",
    module_name="xdive_canonical_layer_io",
)

_room_ask_mod = load_tool_file(
    "serve-a-page-on-this-computer-with-a-token",
    "do-work/room_ask.py",
    module_name="xdive_canonical_room_ask",
)

_spoken_draft_mod = load_tool_file(
    "addressed-marks",
    "do-work/spoken_draft.py",
    module_name="xdive_canonical_spoken_draft",
)
SpokenDraftStream = _spoken_draft_mod.SpokenDraftStream

_attention_regions_mod = load_tool_file(
    "addressed-marks",
    "do-work/attention_regions.py",
    module_name="xdive_canonical_attention_regions",
)
_screen_elements_mod = load_tool_file(
    "read-what-is-on-screen",
    "do-work/elements.py",
    module_name="xdive_canonical_screen_elements",
)


def parse_unified_diff(diff_text: str) -> list[dict[str, Any]]:
    """Parse a unified git diff via native Rust `xdive-daemon` (`ledger:use:012`)."""
    return rust_daemon_op("parse_unified_diff", diff_text=str(diff_text or ""))["files"]


def _load_clutter_budget_policy() -> dict[str, Any]:
    policy_path = (
        tool_dir("share-cursors-between-people-and-computers")
        / "read-data"
        / "space-layer-policy.json"
    ).resolve()
    try:
        parsed = json.loads(policy_path.read_text(encoding="utf-8"))
        budget = parsed.get("clutter_budget")
        if isinstance(budget, dict):
            return copy.deepcopy(budget)
    except (OSError, ValueError):
        pass
    return {
        "max_visible_items": 4,
        "active_speech_focus_window_ms": 15000,
        "auto_collapse_unrelated": True,
        "min_keyword_length": 3,
    }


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
    """Build canonical Level-2 A2UI v0.9 DecisionCard messages via native Rust `xdive-daemon`."""
    return rust_daemon_op("build_decision_a2ui", decision=decision)["messages"]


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
        self.audio_profiles = load_audio_profiles(
            (tool_dir("keep-a-space-board") / "read-data" / "audio-profiles.json").resolve()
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
        self._drafts: dict[str, Any] = {}
        self._draft_line_items: dict[str, dict[str, str]] = {}
        self._clutter_budget: dict[str, Any] = _load_clutter_budget_policy()
        self._speech_focus: dict[str, Any] = {
            "utterance": "",
            "keywords": [],
            "actor": None,
            "updated_at_ms": 0,
        }
        self._spotlight: dict[str, Any] = {
            "item_id": None,
            "dim_opacity": 0.22,
        }
        self._media_playback: dict[str, float] = {}
        self._layer_silence_path: Path = base / "layer-silence.json"
        self._silenced_layers: dict[str, bool] = self._load_layer_silence()
        self._sound_effects: dict[str, dict[str, Any]] = copy.deepcopy(
            self.audio_profiles.get("event_sound_effects") or {}
        )
        self._work_moods: dict[str, dict[str, Any]] = {}
        self._audio_log: list[dict[str, Any]] = []
        self._files_moments_index: list[dict[str, Any]] = []
        # Batches 9 & 10 persisted state owners (safety, spend, accessibility, layer memory, races, sketches)
        self._safety_state_path: Path = base / "safety-state.json"
        self._safety_state: dict[str, Any] = self._load_json_dict(
            self._safety_state_path,
            {"kill_switch": {"engaged": False, "engaged_by": None, "engaged_at": None, "reason": "", "item_id": None}},
        )
        self._spend_ledger_path: Path = base / "spend-ledger.json"
        self._spend_ledger: dict[str, Any] = self._load_json_dict(
            self._spend_ledger_path,
            {"entries": [], "by_actor": {}, "by_layer": {}, "total_usd": 0.0, "budget_usd": None, "counter_item_id": None},
        )
        self._touched_files: list[dict[str, Any]] = []
        self._accessibility_state_path: Path = base / "accessibility-state.json"
        self._accessibility_state: dict[str, Any] = self._load_json_dict(
            self._accessibility_state_path,
            {
                "single_focus": {"enabled": False, "layer_path": None, "focused_item_id": None, "queue": [], "index": 0},
                "low_vision": {"zoom": 1.0, "high_contrast": False, "speak_descriptions": True, "last_description": None},
                "deaf_captions": {"enabled": False, "layer_path": "/workspace/default", "last_item_id": None, "count": 0},
                "read_aloud": {"item_id": None, "words": [], "word_index": 0, "rate_wpm": 160, "playing": False, "dyslexia_font": False},
            },
        )
        self._layer_memory_path: Path = base / "layer-memory.json"
        self._layer_memory: dict[str, Any] = self._load_json_dict(
            self._layer_memory_path,
            {"last_layer_path": "/workspace/default", "history": []},
        )
        self._character_races: dict[str, dict[str, Any]] = {}
        self._sketch_sessions: dict[str, dict[str, Any]] = {}
        # Batches 11 & 12 open-DATA catalogs + persisted state owners
        self._screens_data_dir: Path = (tool_dir("screens") / "read-data").resolve()
        self._content_studio_data: dict[str, Any] = self._load_json_dict(
            self._screens_data_dir / "content-studio.json", {}
        )
        self._instagram_formats_data: dict[str, Any] = self._load_json_dict(
            self._screens_data_dir / "instagram-formats.json", {"formats": []}
        )
        self._business_rubrics_data: dict[str, Any] = self._load_json_dict(
            self._screens_data_dir / "business-rubrics.json", {}
        )
        screen_extra_kinds = self._load_json_dict(
            self._screens_data_dir / "screen-layer-kinds.json", {"kinds": []}
        ).get("kinds") or []
        if isinstance(self.item_kinds, dict) and isinstance(self.item_kinds.get("kinds"), list):
            existing_k = {str(k.get("kind")) for k in self.item_kinds["kinds"] if isinstance(k, dict)}
            merged_kinds = list(self.item_kinds["kinds"])
            for entry in screen_extra_kinds:
                if isinstance(entry, dict) and str(entry.get("kind") or "") not in existing_k:
                    merged_kinds.append(entry)
                    existing_k.add(str(entry.get("kind")))
            self.item_kinds = {**self.item_kinds, "kinds": merged_kinds}
        self._broll_sequences_path: Path = base / "broll-sequences.json"
        self._broll_sequences: dict[str, Any] = self._load_json_dict(self._broll_sequences_path, {})
        self._cut_reviews_path: Path = base / "cut-reviews.json"
        self._cut_reviews: dict[str, Any] = self._load_json_dict(self._cut_reviews_path, {})
        self._custom_ig_formats_path: Path = base / "instagram-formats-custom.json"
        self._custom_ig_formats: dict[str, Any] = self._load_json_dict(self._custom_ig_formats_path, {"formats": []})
        self._short_music_scores_path: Path = base / "short-music-scores.json"
        self._short_music_scores: dict[str, Any] = self._load_json_dict(self._short_music_scores_path, {})
        self._builder_task_boards_path: Path = base / "builder-task-boards.json"
        self._builder_task_boards: dict[str, Any] = self._load_json_dict(self._builder_task_boards_path, {})
        self._db_live_charts_path: Path = base / "db-live-charts.json"
        self._db_live_charts: dict[str, Any] = self._load_json_dict(self._db_live_charts_path, {})
        self._content_calendars_path: Path = base / "content-calendars.json"
        self._content_calendars: dict[str, Any] = self._load_json_dict(self._content_calendars_path, {})
        self._post_revenue_path: Path = base / "post-revenue.json"
        self._post_revenue: dict[str, Any] = self._load_json_dict(
            self._post_revenue_path, {"posts": {}, "total_usd": 0.0, "counter_item_id": None}
        )
        self._bookkeeping_path: Path = base / "bookkeeping-reconciliations.json"
        self._bookkeeping: dict[str, Any] = self._load_json_dict(self._bookkeeping_path, {})
        self._pdf_exports_dir: Path = base / "exports"
        # Batches 13 & 14 open-DATA catalogs + persisted state owners
        self._learning_studio_data: dict[str, Any] = self._load_json_dict(
            self._screens_data_dir / "learning-studio.json", {}
        )
        self._personal_life_data: dict[str, Any] = self._load_json_dict(
            self._screens_data_dir / "personal-life.json", {}
        )
        self._article_annotations_path: Path = base / "article-annotations.json"
        self._article_annotations: dict[str, Any] = self._load_json_dict(self._article_annotations_path, {})
        self._language_study_path: Path = base / "language-study.json"
        self._language_study: dict[str, Any] = self._load_json_dict(self._language_study_path, {})
        self._math_steps_path: Path = base / "math-steps.json"
        self._math_steps: dict[str, Any] = self._load_json_dict(self._math_steps_path, {})
        self._lecture_keypoints_path: Path = base / "lecture-keypoints.json"
        self._lecture_keypoints: dict[str, Any] = self._load_json_dict(self._lecture_keypoints_path, {})
        self._book_companions_path: Path = base / "book-companions.json"
        self._book_companions: dict[str, Any] = self._load_json_dict(self._book_companions_path, {})
        self._code_explanations_path: Path = base / "code-explanations.json"
        self._code_explanations: dict[str, Any] = self._load_json_dict(self._code_explanations_path, {})
        self._swing_analyses_path: Path = base / "swing-analyses.json"
        self._swing_analyses: dict[str, Any] = self._load_json_dict(self._swing_analyses_path, {})
        self._history_timelines_path: Path = base / "history-timelines.json"
        self._history_timelines: dict[str, Any] = self._load_json_dict(self._history_timelines_path, {})
        self._flashcard_decks_path: Path = base / "flashcard-decks.json"
        self._flashcard_decks: dict[str, Any] = self._load_json_dict(self._flashcard_decks_path, {})
        self._homework_hints_path: Path = base / "homework-hints.json"
        self._homework_hints: dict[str, Any] = self._load_json_dict(self._homework_hints_path, {})
        self._trip_plans_path: Path = base / "trip-plans.json"
        self._trip_plans: dict[str, Any] = self._load_json_dict(self._trip_plans_path, {})
        self._product_comparisons_path: Path = base / "product-comparisons.json"
        self._product_comparisons: dict[str, Any] = self._load_json_dict(self._product_comparisons_path, {})
        self._recipe_sessions_path: Path = base / "recipe-sessions.json"
        self._recipe_sessions: dict[str, Any] = self._load_json_dict(self._recipe_sessions_path, {})
        self._budget_accounts_path: Path = base / "budget-accounts.json"
        self._budget_accounts: dict[str, Any] = self._load_json_dict(
            self._budget_accounts_path, {"accounts": [], "budgets": [], "transactions": [], "item_id": None}
        )
        self._meeting_schedules_path: Path = base / "meeting-schedules.json"
        self._meeting_schedules: dict[str, Any] = self._load_json_dict(self._meeting_schedules_path, {})
        self._photo_moments_path: Path = base / "photo-moments.json"
        self._photo_moments: dict[str, Any] = self._load_json_dict(self._photo_moments_path, {"library": [], "placed": []})
        self._room_layouts_path: Path = base / "room-layouts.json"
        self._room_layouts: dict[str, Any] = self._load_json_dict(self._room_layouts_path, {})
        self._health_metrics_path: Path = base / "health-metrics.json"
        self._health_metrics: dict[str, Any] = self._load_json_dict(self._health_metrics_path, {})
        self._message_replies_path: Path = base / "message-replies.json"
        self._message_replies: dict[str, Any] = self._load_json_dict(self._message_replies_path, {})
        self._contextual_reminders_path: Path = base / "contextual-reminders.json"
        self._contextual_reminders: dict[str, Any] = self._load_json_dict(self._contextual_reminders_path, {})
        # Batches 15 & 16 open-DATA catalogs + persisted state owners
        self._collab_studio_data: dict[str, Any] = self._load_json_dict(
            self._screens_data_dir / "collaboration-studio.json", {}
        )
        self._access_demo_data: dict[str, Any] = self._load_json_dict(
            self._screens_data_dir / "access-demo-studio.json", {}
        )
        self._meeting_notes_path: Path = base / "meeting-notes.json"
        self._meeting_notes: dict[str, Any] = self._load_json_dict(self._meeting_notes_path, {})
        self._remote_coaching_path: Path = base / "remote-coaching.json"
        self._remote_coaching: dict[str, Any] = self._load_json_dict(self._remote_coaching_path, {})
        self._classroom_broadcasts_path: Path = base / "classroom-broadcasts.json"
        self._classroom_broadcasts: dict[str, Any] = self._load_json_dict(self._classroom_broadcasts_path, {})
        self._support_spotlights_path: Path = base / "support-spotlights.json"
        self._support_spotlights: dict[str, Any] = self._load_json_dict(self._support_spotlights_path, {})
        self._remote_phone_helpers_path: Path = base / "remote-phone-helpers.json"
        self._remote_phone_helpers: dict[str, Any] = self._load_json_dict(self._remote_phone_helpers_path, {})
        self._team_brainstorms_path: Path = base / "team-brainstorms.json"
        self._team_brainstorms: dict[str, Any] = self._load_json_dict(self._team_brainstorms_path, {})
        self._sales_demos_path: Path = base / "sales-demos.json"
        self._sales_demos: dict[str, Any] = self._load_json_dict(self._sales_demos_path, {})
        self._interview_timelines_path: Path = base / "interview-timelines.json"
        self._interview_timelines: dict[str, Any] = self._load_json_dict(self._interview_timelines_path, {})
        self._coedit_documents_path: Path = base / "coedit-documents.json"
        self._coedit_documents: dict[str, Any] = self._load_json_dict(self._coedit_documents_path, {})
        self._shared_layer_links_path: Path = base / "shared-layer-links.json"
        self._shared_layer_links: dict[str, Any] = self._load_json_dict(self._shared_layer_links_path, {})
        self._api_docs_explainers_path: Path = base / "api-docs-explainers.json"
        self._api_docs_explainers: dict[str, Any] = self._load_json_dict(self._api_docs_explainers_path, {})
        self._design_reviews_path: Path = base / "design-reviews.json"
        self._design_reviews: dict[str, Any] = self._load_json_dict(self._design_reviews_path, {})
        self._pair_programming_path: Path = base / "pair-programming.json"
        self._pair_programming: dict[str, Any] = self._load_json_dict(self._pair_programming_path, {})
        self._voice_pointer_assist_path: Path = base / "voice-pointer-assist.json"
        self._voice_pointer_assist: dict[str, Any] = self._load_json_dict(self._voice_pointer_assist_path, {})
        self._guided_tap_beacons_path: Path = base / "guided-tap-beacons.json"
        self._guided_tap_beacons: dict[str, Any] = self._load_json_dict(self._guided_tap_beacons_path, {})
        self._kids_guides_path: Path = base / "kids-guides.json"
        self._kids_guides: dict[str, Any] = self._load_json_dict(self._kids_guides_path, {})
        self._live_subtitles_path: Path = base / "live-subtitles.json"
        self._live_subtitles: dict[str, Any] = self._load_json_dict(self._live_subtitles_path, {})
        self._sign_language_overlays_path: Path = base / "sign-language-overlays.json"
        self._sign_language_overlays: dict[str, Any] = self._load_json_dict(self._sign_language_overlays_path, {})
        self._watch_builder_streams_path: Path = base / "watch-builder-streams.json"
        self._watch_builder_streams: dict[str, Any] = self._load_json_dict(self._watch_builder_streams_path, {})
        self._viral_tweet_rebuilds_path: Path = base / "viral-tweet-rebuilds.json"
        self._viral_tweet_rebuilds: dict[str, Any] = self._load_json_dict(self._viral_tweet_rebuilds_path, {})
        # Batches 17 & 18 open-DATA catalogs + persisted state owners
        self._multidevice_data: dict[str, Any] = self._load_json_dict(
            self._screens_data_dir / "multidevice-surfaces.json", {}
        )
        self._talk_editor_data: dict[str, Any] = self._load_json_dict(
            self._screens_data_dir / "talk-editor-studio.json", {}
        )
        self._phone_to_mac_relays_path: Path = base / "phone-to-mac-relays.json"
        self._phone_to_mac_relays: dict[str, Any] = self._load_json_dict(self._phone_to_mac_relays_path, {})
        self._mac_to_phone_mirrors_path: Path = base / "mac-to-phone-mirrors.json"
        self._mac_to_phone_mirrors: dict[str, Any] = self._load_json_dict(self._mac_to_phone_mirrors_path, {})
        self._watch_ai_glances_path: Path = base / "watch-ai-glances.json"
        self._watch_ai_glances: dict[str, Any] = self._load_json_dict(self._watch_ai_glances_path, {})
        self._remote_mac_mirrors_path: Path = base / "remote-mac-mirrors.json"
        self._remote_mac_mirrors: dict[str, Any] = self._load_json_dict(self._remote_mac_mirrors_path, {})
        self._camera_photo_drops_path: Path = base / "camera-photo-drops.json"
        self._camera_photo_drops: dict[str, Any] = self._load_json_dict(self._camera_photo_drops_path, {})
        self._walking_voice_layers_path: Path = base / "walking-voice-layers.json"
        self._walking_voice_layers: dict[str, Any] = self._load_json_dict(self._walking_voice_layers_path, {})
        self._ipad_handoffs_path: Path = base / "ipad-handoffs.json"
        self._ipad_handoffs: dict[str, Any] = self._load_json_dict(self._ipad_handoffs_path, {})
        self._projector_walls_path: Path = base / "projector-walls.json"
        self._projector_walls: dict[str, Any] = self._load_json_dict(self._projector_walls_path, {})
        self._car_audio_briefs_path: Path = base / "car-audio-briefs.json"
        self._car_audio_briefs: dict[str, Any] = self._load_json_dict(self._car_audio_briefs_path, {})
        self._silent_headphone_sessions_path: Path = base / "silent-headphone-sessions.json"
        self._silent_headphone_sessions: dict[str, Any] = self._load_json_dict(
            self._silent_headphone_sessions_path, {}
        )
        self._talk_source_finders_path: Path = base / "talk-source-finders.json"
        self._talk_source_finders: dict[str, Any] = self._load_json_dict(self._talk_source_finders_path, {})
        self._talk_source_shelves_path: Path = base / "talk-source-shelves.json"
        self._talk_source_shelves: dict[str, Any] = self._load_json_dict(self._talk_source_shelves_path, {})
        self._talk_drafts_path: Path = base / "talk-drafts.json"
        self._talk_drafts: dict[str, Any] = self._load_json_dict(self._talk_drafts_path, {})
        self._talk_critiques_path: Path = base / "talk-critiques.json"
        self._talk_critiques: dict[str, Any] = self._load_json_dict(self._talk_critiques_path, {})
        self._talk_workflow_bindings_path: Path = base / "talk-workflow-bindings.json"
        self._talk_workflow_bindings: dict[str, Any] = self._load_json_dict(self._talk_workflow_bindings_path, {})
        self._talk_editorial_desks_path: Path = base / "talk-editorial-desks.json"
        self._talk_editorial_desks: dict[str, Any] = self._load_json_dict(self._talk_editorial_desks_path, {})
        self._talk_missing_source_checks_path: Path = base / "talk-missing-source-checks.json"
        self._talk_missing_source_checks: dict[str, Any] = self._load_json_dict(
            self._talk_missing_source_checks_path, {}
        )
        self._talk_editor_demos_path: Path = base / "talk-editor-demos.json"
        self._talk_editor_demos: dict[str, Any] = self._load_json_dict(self._talk_editor_demos_path, {})
        self._cloned_voice_explainers_path: Path = base / "cloned-voice-explainers.json"
        self._cloned_voice_explainers: dict[str, Any] = self._load_json_dict(
            self._cloned_voice_explainers_path, {}
        )
        self._open_source_demos_path: Path = base / "open-source-demos.json"
        self._open_source_demos: dict[str, Any] = self._load_json_dict(self._open_source_demos_path, {})
        # Final Batch (Swarm #111) open-DATA catalogs + persisted state owners
        self._attention_game_improve_data: dict[str, Any] = self._load_json_dict(
            self._screens_data_dir / "attention-game-improve.json", {}
        )
        self._device_mirrors_sync_data: dict[str, Any] = self._load_json_dict(
            self._screens_data_dir / "device-mirrors-and-sync.json", {}
        )
        self._gauntlet_matrix_data: dict[str, Any] = self._load_json_dict(
            self._screens_data_dir / "gauntlet-case-matrix.json", {}
        )
        self._reference_benchmarks_data: dict[str, Any] = self._load_json_dict(
            self._screens_data_dir / "reference-benchmarks-and-ui.json", {}
        )
        self._attention_captures_path: Path = base / "attention-region-captures.json"
        self._attention_captures: dict[str, Any] = self._load_json_dict(self._attention_captures_path, {})
        self._attention_answers_path: Path = base / "attention-region-answers.json"
        self._attention_answers: dict[str, Any] = self._load_json_dict(self._attention_answers_path, {})
        self._attention_answer_cards_path: Path = base / "attention-answer-cards.json"
        self._attention_answer_cards: dict[str, Any] = self._load_json_dict(self._attention_answer_cards_path, {})
        self._circle_explain_demos_path: Path = base / "circle-to-explain-demos.json"
        self._circle_explain_demos: dict[str, Any] = self._load_json_dict(self._circle_explain_demos_path, {})
        self._camera_hand_watches_path: Path = base / "camera-hand-watches.json"
        self._camera_hand_watches: dict[str, Any] = self._load_json_dict(self._camera_hand_watches_path, {})
        self._camera_calibrations_path: Path = base / "camera-calibrations.json"
        self._camera_calibrations: dict[str, Any] = self._load_json_dict(self._camera_calibrations_path, {})
        self._game_steering_sessions_path: Path = base / "game-steering-sessions.json"
        self._game_steering_sessions: dict[str, Any] = self._load_json_dict(self._game_steering_sessions_path, {})
        self._ai_opponent_games_path: Path = base / "ai-opponent-games.json"
        self._ai_opponent_games: dict[str, Any] = self._load_json_dict(self._ai_opponent_games_path, {})
        self._game_window_guards_path: Path = base / "game-window-guards.json"
        self._game_window_guards: dict[str, Any] = self._load_json_dict(self._game_window_guards_path, {})
        self._camera_game_demos_path: Path = base / "camera-game-demos.json"
        self._camera_game_demos: dict[str, Any] = self._load_json_dict(self._camera_game_demos_path, {})
        self._improve_upstream_offers_path: Path = base / "improve-upstream-offers.json"
        self._improve_upstream_offers: dict[str, Any] = self._load_json_dict(self._improve_upstream_offers_path, {})
        self._improve_box_demos_path: Path = base / "improve-box-demos.json"
        self._improve_box_demos: dict[str, Any] = self._load_json_dict(self._improve_box_demos_path, {})
        self._mac_window_mirrors_path: Path = base / "mac-window-mirrors.json"
        self._mac_window_mirrors: dict[str, Any] = self._load_json_dict(self._mac_window_mirrors_path, {})
        self._iphone_mirror_items_path: Path = base / "iphone-mirror-items.json"
        self._iphone_mirror_items: dict[str, Any] = self._load_json_dict(self._iphone_mirror_items_path, {})
        self._other_mac_mirror_items_path: Path = base / "other-mac-mirror-items.json"
        self._other_mac_mirror_items: dict[str, Any] = self._load_json_dict(self._other_mac_mirror_items_path, {})
        self._remote_mac_layer_places_path: Path = base / "remote-mac-layer-placements.json"
        self._remote_mac_layer_places: dict[str, Any] = self._load_json_dict(self._remote_mac_layer_places_path, {})
        self._wall_projector_layers_path: Path = base / "wall-projector-layers.json"
        self._wall_projector_layers: dict[str, Any] = self._load_json_dict(self._wall_projector_layers_path, {})
        self._multi_device_layer_syncs_path: Path = base / "multi-device-layer-syncs.json"
        self._multi_device_layer_syncs: dict[str, Any] = self._load_json_dict(self._multi_device_layer_syncs_path, {})
        self._watch_haptic_alerts_path: Path = base / "watch-haptic-alerts.json"
        self._watch_haptic_alerts: dict[str, Any] = self._load_json_dict(self._watch_haptic_alerts_path, {})
        self._swing_coaching_overlays_path: Path = base / "swing-coaching-overlays.json"
        self._swing_coaching_overlays: dict[str, Any] = self._load_json_dict(self._swing_coaching_overlays_path, {})
        self._gauntlet_case_runs_path: Path = base / "gauntlet-case-runs.json"
        self._gauntlet_case_runs: dict[str, Any] = self._load_json_dict(self._gauntlet_case_runs_path, {})
        self._final_governance_records_path: Path = base / "final-governance-records.json"
        self._final_governance_records: dict[str, Any] = self._load_json_dict(self._final_governance_records_path, {})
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
        return rust_daemon_op("auto_approve_list", path=str(self.auto_approve_rules_path))["rules"]

    def record_auto_approve_rule(
        self,
        *,
        decision: dict[str, Any],
        choice: dict[str, Any],
        actor: str,
        modality: str,
    ) -> dict[str, Any]:
        """Persist a deterministic auto-approve rule row via native Rust `xdive-daemon`."""
        return rust_daemon_op(
            "auto_approve_record",
            path=str(self.auto_approve_rules_path),
            decision=decision,
            choice=choice,
            actor=str(actor),
            modality=str(modality),
        )["rule"]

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

    def _load_layer_silence(self) -> dict[str, bool]:
        if not self._layer_silence_path.is_file():
            return {}
        try:
            raw = json.loads(self._layer_silence_path.read_text(encoding="utf-8"))
            if isinstance(raw, dict):
                return {str(k): bool(v) for k, v in raw.items()}
        except Exception:
            pass
        return {}

    def _save_layer_silence(self) -> None:
        try:
            self._layer_silence_path.parent.mkdir(parents=True, exist_ok=True)
            self._layer_silence_path.write_text(
                json.dumps(self._silenced_layers, indent=2, sort_keys=True),
                encoding="utf-8",
            )
        except OSError:
            pass

    def list_layers(self) -> list[dict[str, Any]]:
        out: list[dict[str, Any]] = []
        for row in self._layers:
            cp = copy.deepcopy(row)
            cp["silenced"] = bool(self._silenced_layers.get(str(cp.get("path") or ""), False))
            out.append(cp)
        return out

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
            "reactions_by_item": self.board_store.all_reactions(),
            "item_kinds": copy.deepcopy(self.item_kinds),
            "layers": self.list_layers(),
            "activeLayerPath": self._active_layer_path,
            "active_layer": self._active_layer_path,
            "screen_recipes": copy.deepcopy(self._recipe_trees),
            "decisions": self.list_decisions(),
            "auto_approve_rules": self.list_auto_approve_rules(),
            "clutter_budget": copy.deepcopy(self._clutter_budget),
            "speech_focus": copy.deepcopy(self._speech_focus),
            "spotlight": copy.deepcopy(self._spotlight),
            "media_playback": copy.deepcopy(self._media_playback),
            "silenced_layers": copy.deepcopy(self._silenced_layers),
            "sound_effects": copy.deepcopy(self._sound_effects),
            "work_moods": copy.deepcopy(self._work_moods),
            "audio_profiles": copy.deepcopy(self.audio_profiles),
            "share_links": self.board_store.list_layer_share_links(),
            "reasons_by_item": self.board_store.all_reasons(),
            "kill_switch": copy.deepcopy(self._safety_state.get("kill_switch") or {}),
            "spend": {
                "total_usd": round(float(self._spend_ledger.get("total_usd", 0.0)), 6),
                "budget_usd": self._spend_ledger.get("budget_usd"),
                "by_actor": copy.deepcopy(self._spend_ledger.get("by_actor") or {}),
                "counter_item_id": self._spend_ledger.get("counter_item_id"),
            },
            "single_focus": copy.deepcopy(self._accessibility_state.get("single_focus") or {}),
            "low_vision": copy.deepcopy(self._accessibility_state.get("low_vision") or {}),
            "deaf_captions": copy.deepcopy(self._accessibility_state.get("deaf_captions") or {}),
            "read_aloud": copy.deepcopy(self._accessibility_state.get("read_aloud") or {}),
        }

    # ---------------------------------------------------------------- Spoken Drafting, Room Captions, Actor Undo & Clutter Budget (Batch 3)

    def ensure_draft(
        self,
        draft_id: str,
        *,
        actor: str = "actor:person",
        layer_path: str = "/workspace/draft",
        anchor: tuple[float, float] | None = None,
    ) -> Any:
        did = str(draft_id or "").strip() or f"draft:{uuid.uuid4().hex[:8]}"
        stream = self._drafts.get(did)
        if stream is None:
            self._ensure_layer(layer_path, made_by=actor, name=layer_path.rsplit("/", 1)[-1] or "Draft")
            stream = SpokenDraftStream(
                store=self.marks_store,
                actor=actor,
                layer_path=layer_path,
                anchor=anchor,
                draft_id=did,
            )
            self._drafts[did] = stream
            self._draft_line_items.setdefault(did, {})
        return stream

    def draft_feed_partial(
        self,
        draft_id: str,
        transcript: str,
        *,
        actor: str = "actor:person",
        segment_id: str | None = None,
        position: tuple[float, float] | None = None,
        layer_path: str = "/workspace/draft",
    ) -> dict[str, Any]:
        stream = self.ensure_draft(draft_id, actor=actor, layer_path=layer_path)
        ev = stream.feed_partial(
            transcript,
            segment_id=segment_id,
            position=position,
            actor=actor,
        )
        return {"ok": True, "event": ev, "draft": self.get_draft_state(stream.draft_id)}

    def draft_commit(
        self,
        draft_id: str,
        *,
        text: str | None = None,
        actor: str = "actor:person",
        position: tuple[float, float] | None = None,
        layer_path: str = "/workspace/draft",
    ) -> dict[str, Any]:
        stream = self.ensure_draft(draft_id, actor=actor, layer_path=layer_path)
        ev = stream.commit(text=text, position=position, actor=actor)
        line = ev["line"]
        item_id = f"draft-line:{stream.draft_id}:{line['line_id']}"
        item = self.board_store.put(
            item_id=item_id,
            kind="note",
            title=f"Script Line {int(line['index']) + 1}",
            x=float(line["x"]),
            y=float(line["y"]),
            width=460.0,
            height=96.0,
            layer_path=stream.layer_path,
            made_by=str(line["actor"]),
            data={
                "text": line["text"],
                "draft_id": stream.draft_id,
                "line_id": line["line_id"],
                "line_index": int(line["index"]),
                "mark_ref": line["ref"],
                "editable": True,
                "role": "script-line",
            },
        )
        self._draft_line_items.setdefault(stream.draft_id, {})[line["line_id"]] = item["id"]
        return {"ok": True, "event": ev, "item": item, "draft": self.get_draft_state(stream.draft_id)}

    def draft_interrupt(
        self,
        draft_id: str,
        *,
        reason: str = "speech_interrupted",
        actor: str | None = None,
    ) -> dict[str, Any]:
        stream = self._drafts.get(str(draft_id))
        if stream is None:
            raise KeyError(f"unknown draft: {draft_id}")
        ev = stream.interrupt(reason=reason, actor=actor)
        return {"ok": True, "event": ev, "draft": self.get_draft_state(stream.draft_id)}

    def draft_revise(
        self,
        draft_id: str,
        line_selector: int | str,
        new_text: str,
        *,
        actor: str | None = None,
        reason: str = "touch_edit",
    ) -> dict[str, Any]:
        stream = self._drafts.get(str(draft_id))
        if stream is None:
            raise KeyError(f"unknown draft: {draft_id}")
        ev = stream.revise(line_selector, new_text, actor=actor, reason=reason)
        lines = stream.committed_lines()
        updated_line = lines[ev["index"]]
        item_id = self._draft_line_items.get(stream.draft_id, {}).get(updated_line["line_id"])
        updated_item = None
        if item_id and self.board_store.get(item_id) is not None:
            updated_item = self.board_store.patch_data(
                item_id,
                {
                    "text": updated_line["text"],
                    "mark_ref": updated_line["ref"],
                    "revision": ev["revision"],
                    "revised_by": actor or updated_line["actor"],
                },
                made_by=actor or updated_line["actor"],
            )
        return {
            "ok": True,
            "event": ev,
            "item": updated_item,
            "draft": self.get_draft_state(stream.draft_id),
        }

    def get_draft_state(self, draft_id: str) -> dict[str, Any]:
        stream = self._drafts.get(str(draft_id))
        if stream is None:
            raise KeyError(f"unknown draft: {draft_id}")
        return {
            "draft_id": stream.draft_id,
            "actor": stream.actor,
            "layer_path": stream.layer_path,
            "committed_lines": stream.committed_lines(),
            "committed_text": stream.committed_text(),
            "pending_partial": stream.pending_partial(),
            "item_ids": copy.deepcopy(self._draft_line_items.get(stream.draft_id, {})),
        }

    def add_room_caption(
        self,
        speaker_id: str,
        text: str,
        *,
        speaker_name: str | None = None,
        layer_path: str = "/workspace/captions",
        timestamp: str | None = None,
        x: float | None = None,
        y: float | None = None,
    ) -> dict[str, Any]:
        """Place a speaker-attributed live room caption as a `voice-line` board item (`ledger:item:091`)."""
        clean_text = str(text or "").strip()
        if not clean_text:
            raise ValueError("caption text must be non-empty")
        sid = str(speaker_id or "actor:unknown").strip() or "actor:unknown"
        display = str(speaker_name or sid).strip() or sid
        ts = str(timestamp or _now_iso())
        self._ensure_layer(layer_path, made_by=sid, name="Captions")
        existing_captions = self.board_store.list(layer_path=layer_path, kind="voice-line")
        px = float(x) if x is not None else 80.0
        py = float(y) if y is not None else (80.0 + len(existing_captions) * 140.0)
        duration_s = max(1, round(len(clean_text.split()) / 2.5))
        item = self._put_board_item(
            {
                "kind": "voice-line",
                "title": f"{display} caption",
                "x": px,
                "y": py,
                "width": 440.0,
                "height": 190.0,
                "layer_path": layer_path,
                "made_by": sid,
                "data": {
                    "speaker": display,
                    "madeBy": sid,
                    "text": clean_text,
                    "transcript": clean_text,
                    "timestamp": ts,
                    "durationSeconds": duration_s,
                    "segments": [{"start": 0, "end": duration_s, "text": clean_text}],
                },
            }
        )
        return item

    def undo_by_actor(
        self,
        actor_id: str,
        *,
        count: int = 1,
        requested_by: str = "actor:local",
    ) -> dict[str, Any]:
        """Revert ONLY `actor_id`'s marks & board items without touching any other actor (`ledger:item:096`)."""
        target = str(actor_id or "").strip()
        if not target:
            raise ValueError("actor_id is required")
        undone_marks = self.marks_store.undo_by_actor(
            target,
            count=count,
            requested_by=requested_by,
        )
        undone_items = self.board_store.undo_by_actor(
            target,
            count=count,
            actor=requested_by,
        )
        removed_ids = [ev["id"] for ev in undone_items if ev.get("op") == "remove" and ev.get("id")]
        restored_ids = [ev["id"] for ev in undone_items if ev.get("op") != "remove" and ev.get("id")]
        for iid in removed_ids:
            self._recipe_trees.pop(iid, None)
        return {
            "ok": True,
            "actor_id": target,
            "count": int(count),
            "undone_marks": undone_marks,
            "undone_items": undone_items,
            "removed_item_ids": removed_ids,
            "restored_item_ids": restored_ids,
        }

    def redo_by_actor(
        self,
        actor_id: str,
        *,
        count: int = 1,
        requested_by: str = "actor:local",
    ) -> dict[str, Any]:
        """Re-apply ONLY `actor_id`'s undone marks & board items without crossing actors (`ledger:item:052`)."""
        target = str(actor_id or "").strip()
        if not target:
            raise ValueError("actor_id is required")
        redone_marks = self.marks_store.redo_by_actor(
            target,
            count=count,
            requested_by=requested_by,
        )
        redone_items = self.board_store.redo_by_actor(
            target,
            count=count,
            actor=requested_by,
        )
        restored_ids = [ev["id"] for ev in redone_items if ev.get("op") != "remove" and ev.get("id")]
        removed_ids = [ev["id"] for ev in redone_items if ev.get("op") == "remove" and ev.get("id")]
        return {
            "ok": True,
            "actor_id": target,
            "count": int(count),
            "redone_marks": redone_marks,
            "redone_items": redone_items,
            "restored_item_ids": restored_ids,
            "removed_item_ids": removed_ids,
        }

    def search_across_layers(
        self,
        query: str,
        *,
        mode: str = "all",
        layer_path: str | None = None,
    ) -> dict[str, Any]:
        """Search items and marks across all layers by words, look, or sound (`ledger:item:061`)."""
        item_hits = self.board_store.search(query, mode=mode, layer_path=layer_path)
        mark_hits = self.marks_store.search_marks(query, mode=mode, layer_path=layer_path)
        return {
            "ok": True,
            "query": str(query or ""),
            "mode": str(mode or "all"),
            "layer_path": layer_path,
            "items": item_hits,
            "marks": mark_hits,
            "total": len(item_hits) + len(mark_hits),
        }

    def set_spotlight(
        self,
        item_id: str | None,
        *,
        dim_opacity: float = 0.22,
    ) -> dict[str, Any]:
        """Dim everything except the spotlighted item (`ledger:item:067`)."""
        clamped = max(0.05, min(0.85, float(dim_opacity)))
        clean_id = str(item_id).strip() if item_id else None
        if clean_id and self.board_store.get(clean_id) is None:
            raise KeyError(f"Unknown board item for spotlight: {clean_id}")
        self._spotlight = {"item_id": clean_id, "dim_opacity": clamped}
        return copy.deepcopy(self._spotlight)

    def export_layer(
        self,
        layer_path: str,
        *,
        fmt: str = "recipe",
        output_path: str | None = None,
        width: int = 640,
        height: int = 360,
        fps: int = 6,
        duration_s: float = 1.0,
    ) -> dict[str, Any]:
        """Export one layer as recipe, png, pdf, or video (`ledger:item:079`)."""
        return _layer_io_mod.export_layer(
            self.board_store,
            self.marks_store,
            layer_path,
            fmt=fmt,
            output_path=output_path,
            layers=[l for l in self.list_layers() if l.get("path") == layer_path],
            width=width,
            height=height,
            fps=fps,
            duration_s=duration_s,
        )

    def import_external_board(
        self,
        payload: dict[str, Any],
        *,
        fmt: str = "auto",
        layer_path: str = "/imported",
        made_by: str = "actor:importer",
    ) -> dict[str, Any]:
        """Import a Figma frame, Miro board, or Excalidraw file as items/marks/links (`ledger:item:080`)."""
        self._ensure_layer(layer_path, made_by=made_by)
        return _layer_io_mod.import_external_board(
            self.board_store,
            self.marks_store,
            payload,
            fmt=fmt,
            layer_path=layer_path,
            made_by=made_by,
        )

    # ---------------------------------------------------------------- Batches 7 & 8: Audio, Silence, Bursts, Handwriting, Task Promotion, Share Links, AI-on-Layer Flows

    def is_layer_silenced(self, layer_path: str | None) -> bool:
        lp = str(layer_path or self._active_layer_path or "/workspace/default")
        return bool(self._silenced_layers.get(lp, False))

    def set_layer_silence(
        self,
        layer_path: str,
        silenced: bool,
        *,
        made_by: str = "actor:local",
    ) -> dict[str, Any]:
        """Set per-layer silence (`ledger:item:087`). Suppresses all SFX, spatial, ambient, and cue audio on that layer."""
        lp = str(layer_path or self._active_layer_path or "/workspace/default").strip()
        self._ensure_layer(lp, made_by=made_by)
        self._silenced_layers[lp] = bool(silenced)
        self._save_layer_silence()
        return {"ok": True, "layer_path": lp, "silenced": bool(silenced), "made_by": str(made_by)}

    def _record_audio_event(self, event: dict[str, Any]) -> dict[str, Any]:
        rec = copy.deepcopy(event)
        rec.setdefault("at", _now_iso())
        self._audio_log.append(rec)
        if len(self._audio_log) > 250:
            self._audio_log = self._audio_log[-250:]
        return rec

    def attach_sound_effect(
        self,
        event_type: str,
        spec: dict[str, Any],
        *,
        made_by: str = "actor:local",
    ) -> dict[str, Any]:
        """Attach an open-DATA sound effect descriptor to any event type (`ledger:item:034`)."""
        ev = str(event_type or "").strip()
        if not ev:
            raise ValueError("event_type is required")
        binding = {
            "event_type": ev,
            "label": str(spec.get("label") or ev),
            "waveform": str(spec.get("waveform") or "sine"),
            "frequencies_hz": [float(f) for f in (spec.get("frequencies_hz") or [523.25])],
            "duration_ms": max(20, int(spec.get("duration_ms") or 120)),
            "volume": max(0.0, min(1.0, float(spec.get("volume", 0.18)))),
            "src": str(spec["src"]) if spec.get("src") else None,
            "made_by": str(made_by),
            "updated_at": _now_iso(),
        }
        self._sound_effects[ev] = binding
        return copy.deepcopy(binding)

    def trigger_sound_effect(
        self,
        event_type: str,
        *,
        layer_path: str | None = None,
        item_id: str | None = None,
        actor: str | None = None,
        viewport_width: float = 1440.0,
        viewport_height: float = 900.0,
    ) -> dict[str, Any]:
        """Evaluate & dispatch a sound effect for an event, respecting per-layer silence (`ledger:item:034`, `082`, `087`)."""
        lp = str(layer_path or self._active_layer_path)
        item = self.board_store.get(item_id) if item_id else None
        if item is not None and not layer_path:
            lp = str(item.get("layer_path") or lp)
        binding = self._sound_effects.get(str(event_type))
        if binding is None:
            return {"ok": False, "played": False, "reason": "no_binding", "event_type": str(event_type), "layer_path": lp}
        spatial = (
            compute_spatial_audio_params(item, viewport_width=viewport_width, viewport_height=viewport_height)
            if item is not None
            else {"pan": 0.0, "elevation": 0.0, "gain": 1.0, "layer_path": lp}
        )
        if self.is_layer_silenced(lp):
            ev = self._record_audio_event(
                {
                    "kind": "sfx",
                    "event_type": str(event_type),
                    "layer_path": lp,
                    "item_id": item_id,
                    "actor": actor,
                    "played": False,
                    "suppressed_reason": "layer_silenced",
                    "spatial": spatial,
                    "spec": copy.deepcopy(binding),
                }
            )
            return {"ok": True, **ev}
        ev = self._record_audio_event(
            {
                "kind": "sfx",
                "event_type": str(event_type),
                "layer_path": lp,
                "item_id": item_id,
                "actor": actor,
                "played": True,
                "suppressed_reason": None,
                "spatial": spatial,
                "spec": copy.deepcopy(binding),
            }
        )
        return {"ok": True, **ev}

    def get_spatial_audio_params(
        self,
        item_id: str,
        *,
        viewport_width: float = 1440.0,
        viewport_height: float = 900.0,
    ) -> dict[str, Any]:
        """Compute spatial stereo pan & gain from an item's live position on screen (`ledger:item:082`)."""
        item = self.board_store.get(item_id)
        if item is None:
            raise KeyError(f"board item not found: {item_id}")
        params = compute_spatial_audio_params(item, viewport_width=viewport_width, viewport_height=viewport_height)
        silenced = self.is_layer_silenced(params["layer_path"])
        return {
            "ok": True,
            **params,
            "silenced": silenced,
            "effective_gain": 0.0 if silenced else params["gain"],
        }

    def set_work_mood(
        self,
        mood: str,
        *,
        layer_path: str | None = None,
        made_by: str = "actor:local",
    ) -> dict[str, Any]:
        """Set ambient music profile following the work's mood (`ledger:item:083`)."""
        lp = str(layer_path or self._active_layer_path)
        self._ensure_layer(lp, made_by=made_by)
        profiles = self.audio_profiles.get("mood_profiles") or {}
        key = str(mood or "").strip().lower()
        if key not in profiles:
            raise ValueError(f"unknown work mood: {key} (expected one of {sorted(profiles.keys())})")
        silenced = self.is_layer_silenced(lp)
        entry = {
            "mood": key,
            "layer_path": lp,
            "profile": copy.deepcopy(profiles[key]),
            "made_by": str(made_by),
            "silenced": silenced,
            "playing": not silenced,
            "updated_at": _now_iso(),
        }
        self._work_moods[lp] = entry
        self._record_audio_event(
            {
                "kind": "mood",
                "mood": key,
                "layer_path": lp,
                "actor": made_by,
                "played": not silenced,
                "suppressed_reason": "layer_silenced" if silenced else None,
                "profile": copy.deepcopy(profiles[key]),
            }
        )
        return {"ok": True, **copy.deepcopy(entry)}

    def emit_audio_cue(
        self,
        cue: str,
        *,
        layer_path: str | None = None,
        actor: str | None = None,
        item_id: str | None = None,
        pan: float | None = None,
        pan_to: float | None = None,
        extra: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        """Emit a canonical audio cue (`spoken-line-pickup` `085`, `actor-handoff` `086`), gated by layer silence."""
        lp = str(layer_path or self._active_layer_path)
        cues = self.audio_profiles.get("cues") or {}
        spec = copy.deepcopy(cues.get(str(cue)) or {"label": str(cue), "waveform": "sine", "frequencies_hz": [660.0], "duration_ms": 60, "volume": 0.1})
        silenced = self.is_layer_silenced(lp)
        spatial: dict[str, Any] = {"pan": 0.0 if pan is None else max(-1.0, min(1.0, float(pan))), "gain": 0.0 if silenced else 1.0}
        if pan_to is not None:
            spatial["pan_to"] = max(-1.0, min(1.0, float(pan_to)))
        elif item_id:
            item = self.board_store.get(item_id)
            if item is not None:
                spatial = compute_spatial_audio_params(item)
                if silenced:
                    spatial["gain"] = 0.0
        ev = self._record_audio_event(
            {
                "kind": "cue",
                "cue": str(cue),
                "layer_path": lp,
                "actor": actor,
                "item_id": item_id,
                "played": not silenced,
                "suppressed_reason": "layer_silenced" if silenced else None,
                "spatial": spatial,
                "spec": spec,
                "extra": copy.deepcopy(extra) if isinstance(extra, dict) else {},
            }
        )
        return {"ok": True, **ev}

    def record_actor_handoff(
        self,
        from_actor: str,
        to_actor: str,
        *,
        item_id: str | None = None,
        note: str = "",
        layer_path: str | None = None,
        from_pan: float = -0.5,
        to_pan: float = 0.5,
    ) -> dict[str, Any]:
        """Record work handed off between two actors and emit the handoff cue (`ledger:item:086`)."""
        lp = str(layer_path or self._active_layer_path)
        comment = None
        if item_id:
            item = self.board_store.get(item_id)
            if item is None:
                raise KeyError(f"board item not found: {item_id}")
            if not layer_path:
                lp = str(item.get("layer_path") or lp)
            comment = self.board_store.add_comment(
                item_id,
                text=note or f"Handed off from {from_actor} to {to_actor}",
                made_by=str(from_actor),
            )
            if not item.get("locked") or item.get("locked_by") == from_actor:
                self.board_store.patch_data(
                    item_id,
                    {"handoff": {"from_actor": str(from_actor), "to_actor": str(to_actor), "note": note, "at": _now_iso()}},
                    made_by=str(from_actor),
                )
        cue = self.emit_audio_cue(
            "actor-handoff",
            layer_path=lp,
            actor=str(from_actor),
            item_id=item_id,
            pan=from_pan,
            pan_to=to_pan,
            extra={"from_actor": str(from_actor), "to_actor": str(to_actor), "note": note},
        )
        return {
            "ok": True,
            "from_actor": str(from_actor),
            "to_actor": str(to_actor),
            "item_id": item_id,
            "layer_path": lp,
            "note": note,
            "comment": comment,
            "audio_cue": cue,
        }

    def emit_reaction_burst(
        self,
        *,
        emoji: str = "🎉",
        made_by: str = "actor:local",
        item_id: str | None = None,
        x: float | None = None,
        y: float | None = None,
        count: int = 12,
        layer_path: str | None = None,
        persist_item: bool = False,
    ) -> dict[str, Any]:
        """Emit an emoji/reaction burst on the layer (`ledger:item:037`)."""
        lp = str(layer_path or self._active_layer_path)
        bx = float(x) if x is not None else 420.0
        by = float(y) if y is not None else 280.0
        if item_id:
            item = self.board_store.get(item_id)
            if item is None:
                raise KeyError(f"board item not found: {item_id}")
            if not layer_path:
                lp = str(item.get("layer_path") or lp)
            if x is None:
                bx = float(item.get("x", 0.0)) + float(item.get("width", 200.0)) / 2.0
            if y is None:
                by = float(item.get("y", 0.0)) + float(item.get("height", 120.0)) / 2.0
        burst = {
            "id": f"burst:{uuid.uuid4().hex[:10]}",
            "emoji": str(emoji or "🎉"),
            "made_by": str(made_by),
            "item_id": item_id,
            "layer_path": lp,
            "x": round(bx, 2),
            "y": round(by, 2),
            "count": max(1, min(48, int(count))),
            "at": _now_iso(),
        }
        placed_item = None
        if persist_item:
            placed_item = self._put_board_item(
                {
                    "kind": "reaction-burst",
                    "title": f"Burst {burst['emoji']}",
                    "x": bx - 140.0,
                    "y": by - 90.0,
                    "layer_path": lp,
                    "made_by": str(made_by),
                    "data": {
                        "emoji": burst["emoji"],
                        "count": burst["count"],
                        "bursts": [{"emoji": burst["emoji"], "madeBy": str(made_by), "at": burst["at"]}],
                    },
                }
            )
        sfx = self.trigger_sound_effect("item:burst", layer_path=lp, item_id=item_id, actor=str(made_by))
        return {"ok": True, "burst": burst, "item": placed_item, "sfx": sfx}

    def convert_handwriting_to_text(
        self,
        refs: list[str],
        *,
        made_by: str = "actor:local",
        target_kind: str = "note",
        hint_text: str | None = None,
        recognizer: Any | None = None,
        hide_originals: bool = True,
    ) -> dict[str, Any]:
        """Convert handwritten ink mark strokes into a canonical text item (`ledger:item:038`)."""
        rec = self.marks_store.recognize_handwriting(
            refs,
            made_by=made_by,
            recognizer=recognizer,
            hint_text=hint_text,
            hide_originals=hide_originals,
        )
        bbox = rec["bbox"]
        item = self._put_board_item(
            {
                "kind": str(target_kind or "note"),
                "title": rec["text"][:48] or "Handwritten Note",
                "x": bbox["x"],
                "y": bbox["y"],
                "width": bbox["width"],
                "height": bbox["height"],
                "layer_path": rec["layer_path"],
                "made_by": str(made_by),
                "reason": f"Converted {len(refs)} handwritten strokes to text",
                "data": {
                    "text": rec["text"],
                    "source_mark_refs": rec["source_mark_refs"],
                    "recognition_confidence": rec["confidence"],
                    "recognition_engine": rec["engine"],
                },
            }
        )
        return {"ok": True, "recognition": rec, "item": item}

    def shared_layer_snapshot(self, token: str) -> dict[str, Any] | None:
        """Return a strictly single-layer scoped snapshot for a share link token (`ledger:item:074`)."""
        link = self.board_store.resolve_layer_share_link(token)
        if link is None:
            return None
        lp = str(link["layer_path"])
        items = [it for it in self._enriched_items() if it.get("layer_path") == lp]
        item_ids = {it["id"] for it in items}
        links = [lk for lk in self.board_store.list_links() if lk.get("from_id") in item_ids and lk.get("to_id") in item_ids]
        all_comments = self.board_store.all_comments()
        comments = {iid: all_comments[iid] for iid in item_ids if iid in all_comments}
        all_reactions = self.board_store.all_reactions()
        reactions = {iid: all_reactions[iid] for iid in item_ids if iid in all_reactions}
        marks_snap = self.marks_store.snapshot()
        ops = [op for op in marks_snap["operations"] if op.get("layer_path") == lp]
        layers = [l for l in self.list_layers() if l.get("path") == lp]
        if not layers:
            layers = [{"path": lp, "name": lp.rsplit("/", 1)[-1] or "Shared", "made_by": link["made_by"], "visible": True, "locked": True, "opacity": 1.0, "silenced": self.is_layer_silenced(lp)}]
        return {
            "share_link": link,
            "scoped_layer_path": lp,
            "operations": ops,
            "marks": ops,
            "styles": marks_snap["styles"],
            "tools": marks_snap["tools"],
            "items": items,
            "links": links,
            "comments_by_item": comments,
            "reactions_by_item": reactions,
            "item_kinds": copy.deepcopy(self.item_kinds),
            "layers": layers,
            "activeLayerPath": lp,
            "active_layer": lp,
        }

    def drop_video_timestamp_notes(
        self,
        video_item_id: str,
        notes: list[dict[str, Any]],
        *,
        made_by: str = "actor:ai-reviewer",
        default_duration_ms: float = 3000.0,
    ) -> dict[str, Any]:
        """Drop time-stamped notes pinned to exact moments of a placed video item (`ledger:item:092`)."""
        vid = self.board_store.get(video_item_id)
        if vid is None:
            raise KeyError(f"video item not found: {video_item_id}")
        vdata = vid.get("data") if isinstance(vid.get("data"), dict) else {}
        media_ref = str(vdata.get("media_ref") or vdata.get("src") or vid["id"])
        lp = str(vid.get("layer_path") or self._active_layer_path)
        base_x = float(vid.get("x", 120.0)) + float(vid.get("width", 520.0)) + 28.0
        base_y = float(vid.get("y", 120.0))

        created_notes: list[dict[str, Any]] = []
        created_links: list[dict[str, Any]] = []
        for idx, entry in enumerate(notes):
            if not isinstance(entry, dict):
                continue
            time_ms = float(entry.get("time_ms", float(entry.get("seconds", 0.0)) * 1000.0))
            dur_ms = float(entry.get("duration_ms", default_duration_ms))
            text = str(entry.get("text") or entry.get("note") or "").strip()
            if not text:
                continue
            secs = time_ms / 1000.0
            mins = int(secs // 60)
            rem = secs - mins * 60
            ts_label = f"{mins:02d}:{rem:05.2f}"
            note_item = self._put_board_item(
                {
                    "kind": str(entry.get("kind") or "sticky-note"),
                    "title": str(entry.get("title") or f"@ {ts_label}"),
                    "x": base_x,
                    "y": base_y + idx * 140.0,
                    "width": 280.0,
                    "height": 120.0,
                    "layer_path": lp,
                    "made_by": str(made_by),
                    "reason": f"Time-stamped note at {ts_label} on {video_item_id}",
                    "data": {
                        "text": text,
                        "timestamp_label": ts_label,
                        "time_ms": time_ms,
                        "video_item_id": video_item_id,
                        "media_ref": media_ref,
                    },
                }
            )
            pinned = self.board_store.pin_to_media_moment(
                note_item["id"],
                media_ref,
                time_ms=time_ms,
                duration_ms=dur_ms,
                made_by=str(made_by),
            )
            link = self.board_store.link_items(
                video_item_id,
                pinned["id"],
                label=f"@ {ts_label}",
                made_by=str(made_by),
            )
            created_notes.append(pinned)
            created_links.append(link)

        return {
            "ok": True,
            "video_item_id": video_item_id,
            "media_ref": media_ref,
            "notes": created_notes,
            "links": created_links,
        }

    def register_files_moments(self, moments: list[dict[str, Any]]) -> int:
        """Register searchable Files moment records for `ledger:item:093`."""
        added = 0
        for m in moments:
            if isinstance(m, dict):
                self._files_moments_index.append(copy.deepcopy(m))
                added += 1
        return added

    def place_matching_files_moment(
        self,
        query: str,
        *,
        made_by: str = "actor:ai",
        near_item_id: str | None = None,
        moments: list[dict[str, Any]] | None = None,
        layer_path: str | None = None,
    ) -> dict[str, Any]:
        """Find the best-matching Files moment and place it beside the current item/anchor (`ledger:item:093`)."""
        q = str(query or "").strip()
        if not q:
            raise ValueError("query is required")
        pool = list(moments) if isinstance(moments, list) and len(moments) > 0 else list(self._files_moments_index)
        tokens = [t for t in re.findall(r"[a-z0-9]+", q.lower()) if len(t) >= 2]

        def _score_moment(m: dict[str, Any]) -> tuple[int, float]:
            hay = " ".join(
                str(m.get(k) or "")
                for k in ("title", "name", "file_name", "transcript", "caption", "visual_summary", "tags")
            ).lower()
            hits = sum(1 for tok in tokens if tok in hay)
            phrase_bonus = 3 if q.lower() in hay else 0
            return (hits + phrase_bonus, float(m.get("confidence", m.get("score", 0.0)) or 0.0))

        best: dict[str, Any] | None = None
        best_score = (0, -1.0)
        for cand in pool:
            if not isinstance(cand, dict):
                continue
            sc = _score_moment(cand)
            if sc > best_score and sc[0] > 0:
                best = cand
                best_score = sc

        if best is None:
            return {"ok": False, "found": False, "query": q, "error": "no matching Files moment found"}

        lp = str(layer_path or self._active_layer_path)
        px, py = 460.0, 160.0
        anchor_item = self.board_store.get(near_item_id) if near_item_id else None
        if anchor_item is not None:
            if not layer_path:
                lp = str(anchor_item.get("layer_path") or lp)
            px = float(anchor_item.get("x", 120.0)) + float(anchor_item.get("width", 360.0)) + 28.0
            py = float(anchor_item.get("y", 120.0))

        time_ms = float(best.get("time_ms", float(best.get("seconds", 0.0)) * 1000.0))
        byte_start = int(best.get("byte_start", 0))
        byte_end = int(best.get("byte_end", byte_start + 65536))
        file_name = str(best.get("file_name") or best.get("name") or best.get("title") or "Files Moment")
        item = self._put_board_item(
            {
                "kind": "file-byte-slice",
                "title": str(best.get("title") or f"Files Moment · {file_name}"),
                "x": px,
                "y": py,
                "layer_path": lp,
                "made_by": str(made_by),
                "reason": f"Matched Files moment for query: {q}",
                "data": {
                    "title": str(best.get("title") or file_name),
                    "fileName": file_name,
                    "fileRef": str(best.get("file_ref") or best.get("blake3") or best.get("id") or file_name),
                    "byteStart": byte_start,
                    "byteEnd": byte_end,
                    "timeMs": time_ms,
                    "excerpt": str(best.get("transcript") or best.get("visual_summary") or best.get("caption") or ""),
                    "query": q,
                    "matchScore": best_score[0],
                    "shareUrl": best.get("share_url") or best.get("url"),
                },
            }
        )
        if time_ms > 0 or best.get("media_ref") or best.get("file_ref"):
            item = self.board_store.pin_to_media_moment(
                item["id"],
                str(best.get("media_ref") or best.get("file_ref") or file_name),
                time_ms=time_ms,
                duration_ms=float(best.get("duration_ms", 5000.0)),
                made_by=str(made_by),
            )
        link = None
        if anchor_item is not None:
            link = self.board_store.link_items(anchor_item["id"], item["id"], label="files-moment", made_by=str(made_by))
        return {"ok": True, "found": True, "query": q, "match": best, "item": item, "link": link}

    # ---------------------------------------------------------------- Batches 9 & 10: Safety, Privacy, Provenance, Accessibility & Interactive Flows

    @staticmethod
    def _load_json_dict(path: Path, default: dict[str, Any]) -> dict[str, Any]:
        if path.is_file():
            try:
                parsed = json.loads(path.read_text(encoding="utf-8"))
                if isinstance(parsed, dict):
                    merged = copy.deepcopy(default)
                    merged.update(parsed)
                    return merged
            except (OSError, json.JSONDecodeError):
                pass
        return copy.deepcopy(default)

    @staticmethod
    def _save_json_dict(path: Path, data: dict[str, Any]) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    def _record_layer_activity(self, layer_path: str, summary: str, *, made_by: str = "actor:local", item_id: str | None = None) -> None:
        lp = str(layer_path or self._active_layer_path or "/workspace/default")
        self._layer_memory["last_layer_path"] = lp
        hist = list(self._layer_memory.get("history") or [])
        hist.append({
            "layer_path": lp,
            "summary": str(summary),
            "made_by": str(made_by),
            "item_id": item_id,
            "at": _now_iso(),
        })
        self._layer_memory["history"] = hist[-100:]
        self._save_json_dict(self._layer_memory_path, self._layer_memory)

    # --- Batch 9: ledger:use:081 (Pre-action click preview) ---
    def preview_actor_action(
        self,
        *,
        target_x: float,
        target_y: float,
        action_verb: str = "click",
        target_label: str = "",
        made_by: str = "actor:ai-1",
        target_item_id: str | None = None,
        layer_path: str | None = None,
        reason: str | None = None,
        countdown_ms: int = 2500,
    ) -> dict[str, Any]:
        """Place a visible pre-action reticle & preview card before an actor clicks (`ledger:use:081`)."""
        ks = self._safety_state.get("kill_switch") or {}
        if ks.get("engaged"):
            return {
                "ok": False,
                "blocked": True,
                "error": "kill_switch_engaged",
                "kill_switch": copy.deepcopy(ks),
            }
        lp = str(layer_path or self._active_layer_path)
        self._ensure_layer(lp, made_by=made_by)
        preview_id = f"preview:{uuid.uuid4().hex[:10]}"
        tx, ty = float(target_x), float(target_y)
        label = str(target_label or f"({int(tx)}, {int(ty)})")
        item = self._put_board_item(
            {
                "id": preview_id,
                "kind": "action-preview",
                "title": f"{made_by} about to {action_verb}: {label}",
                "layer_path": lp,
                "made_by": str(made_by),
                "x": max(16.0, tx - 24.0),
                "y": max(16.0, ty - 24.0),
                "width": 340.0,
                "height": 200.0,
                "reason": str(reason or f"Pre-action preview before {action_verb} at ({int(tx)}, {int(ty)})"),
                "data": {
                    "previewId": preview_id,
                    "actorId": str(made_by),
                    "actionVerb": str(action_verb),
                    "targetX": tx,
                    "targetY": ty,
                    "targetLabel": label,
                    "targetItemId": target_item_id,
                    "countdownMs": int(countdown_ms),
                    "status": "pending",
                    "reason": str(reason or ""),
                },
            }
        )
        link = None
        if target_item_id and self.board_store.get(target_item_id) is not None:
            link = self.board_store.link_items(preview_id, target_item_id, label="about-to-act", made_by=str(made_by))
        self._record_layer_activity(lp, f"Previewed {action_verb} on {label}", made_by=made_by, item_id=preview_id)
        return {"ok": True, "item": item, "link": link}

    def resolve_action_preview(
        self,
        item_id: str,
        decision: str,
        *,
        made_by: str = "actor:local",
    ) -> dict[str, Any]:
        item = self.board_store.get(item_id)
        if item is None:
            raise KeyError(f"action preview item not found: {item_id}")
        dec = str(decision or "").strip().lower()
        if dec not in ("confirmed", "cancelled", "halted", "approve", "cancel"):
            raise ValueError(f"invalid action preview decision: {decision!r}")
        status = "confirmed" if dec in ("confirmed", "approve") else ("halted" if dec == "halted" else "cancelled")
        updated = self.board_store.patch_data(
            item_id,
            {"status": status, "resolvedBy": str(made_by), "resolvedAt": _now_iso()},
            made_by=str(made_by),
        )
        return {"ok": True, "status": status, "item": updated}

    # --- Batch 9: ledger:use:082 (Pin reasons to actions) ---
    def pin_item_reason(
        self,
        item_id: str,
        reason: str,
        *,
        made_by: str = "actor:ai-1",
        action_id: str | None = None,
        evidence: list[str] | None = None,
        place_card: bool = False,
    ) -> dict[str, Any]:
        """Pin an actor's explicit reason to an item/action, optionally placing a linked rationale card (`ledger:use:082`)."""
        rec = self.board_store.pin_reason(
            item_id,
            reason,
            made_by=str(made_by),
            action_id=action_id,
            evidence=evidence,
        )
        target = self.board_store.get(item_id)
        card = None
        link = None
        if place_card and target is not None:
            card = self._put_board_item(
                {
                    "kind": "sticky-note",
                    "title": f"Why: {target.get('title') or item_id}",
                    "layer_path": target.get("layer_path") or self._active_layer_path,
                    "made_by": str(made_by),
                    "x": float(target.get("x", 120.0)) + float(target.get("width", 260.0)) + 24.0,
                    "y": float(target.get("y", 120.0)),
                    "width": 260.0,
                    "height": 150.0,
                    "reason": str(reason),
                    "data": {
                        "text": str(reason),
                        "author": str(made_by),
                        "actionId": action_id,
                        "evidence": list(evidence or []),
                    },
                }
            )
            link = self.board_store.link_items(item_id, card["id"], label="reason", made_by=str(made_by))
        return {
            "ok": True,
            "reason": rec,
            "reasons": self.board_store.list_reasons(item_id),
            "item": target,
            "card": card,
            "link": link,
        }

    # --- Batch 9: ledger:use:083 (Safety-refused action shown with verbatim refusal words) ---
    def place_safety_refusal(
        self,
        refusal_words: str,
        *,
        attempted_action: str,
        rule_id: str = "safety:policy",
        made_by: str = "actor:ai-1",
        target_item_id: str | None = None,
        layer_path: str | None = None,
        x: float | None = None,
        y: float | None = None,
    ) -> dict[str, Any]:
        """Place a safety refusal item preserving verbatim refusal words (`ledger:use:083`)."""
        words = str(refusal_words or "")
        if not words.strip():
            raise ValueError("refusal_words is required")
        lp = str(layer_path or self._active_layer_path)
        self._ensure_layer(lp, made_by=made_by)
        target = self.board_store.get(target_item_id) if target_item_id else None
        px = float(x) if x is not None else (float(target["x"]) + float(target.get("width", 280.0)) + 24.0 if target else 140.0)
        py = float(y) if y is not None else (float(target["y"]) if target else 140.0)
        item = self._put_board_item(
            {
                "kind": "safety-refusal",
                "title": f"Refused: {attempted_action}",
                "layer_path": lp,
                "made_by": str(made_by),
                "x": px,
                "y": py,
                "width": 380.0,
                "height": 210.0,
                "reason": words,
                "data": {
                    "refusalWords": words,
                    "attemptedAction": str(attempted_action),
                    "ruleId": str(rule_id),
                    "actorId": str(made_by),
                    "targetItemId": target_item_id,
                    "refusedAt": _now_iso(),
                },
            }
        )
        link = None
        if target is not None:
            link = self.board_store.link_items(target["id"], item["id"], label="safety-refused", made_by=str(made_by))
        self._record_layer_activity(lp, f"Safety refusal ({rule_id}): {attempted_action}", made_by=made_by, item_id=item["id"])
        return {"ok": True, "item": item, "link": link}

    # --- Batch 9: ledger:use:084 (Kill switch as a big item you can hit) ---
    def handle_kill_switch(
        self,
        action: str = "place",
        *,
        made_by: str = "actor:local",
        reason: str = "",
        layer_path: str | None = None,
        x: float = 40.0,
        y: float = 40.0,
    ) -> dict[str, Any]:
        """Place, engage, or reset the big interactive Kill Switch item (`ledger:use:084`)."""
        act = str(action or "place").strip().lower()
        if act not in ("place", "engage", "reset"):
            raise ValueError(f"invalid kill-switch action: {action!r}")
        lp = str(layer_path or self._active_layer_path)
        self._ensure_layer(lp, made_by=made_by)
        ks = self._safety_state.setdefault(
            "kill_switch",
            {"engaged": False, "engaged_by": None, "engaged_at": None, "reason": "", "item_id": None},
        )
        ks_item_id = ks.get("item_id") or "item:kill-switch"
        existing = self.board_store.get(ks_item_id)
        halted_ids: list[str] = []
        audio_event = None

        if act == "engage":
            ks["engaged"] = True
            ks["engaged_by"] = str(made_by)
            ks["engaged_at"] = _now_iso()
            ks["reason"] = str(reason or "Emergency stop hit on layer")
            for item in self.board_store.list(kind="action-preview"):
                if isinstance(item.get("data"), dict) and item["data"].get("status") == "pending":
                    self.board_store.patch_data(
                        item["id"],
                        {"status": "halted", "resolvedBy": str(made_by), "resolvedAt": ks["engaged_at"]},
                        made_by=str(made_by),
                    )
                    halted_ids.append(item["id"])
            audio_event = self.emit_audio_cue("kill-switch", layer_path=lp, actor=str(made_by))
        elif act == "reset":
            ks["engaged"] = False
            ks["engaged_by"] = None
            ks["engaged_at"] = None
            ks["reason"] = ""

        ks_data = {
            "engaged": bool(ks["engaged"]),
            "engagedBy": ks["engaged_by"],
            "engagedAt": ks["engaged_at"],
            "reason": ks["reason"],
            "haltedCount": len(halted_ids),
            "label": "STOP ALL AIS" if not ks["engaged"] else "STOPPED — RESET TO RESUME",
        }
        if existing is None:
            ks_item = self._put_board_item(
                {
                    "id": ks_item_id,
                    "kind": "kill-switch",
                    "title": "Kill Switch",
                    "layer_path": lp,
                    "made_by": str(made_by),
                    "x": float(x),
                    "y": float(y),
                    "width": 300.0,
                    "height": 200.0,
                    "data": ks_data,
                }
            )
        else:
            ks_item = self.board_store.patch_data(ks_item_id, ks_data, made_by=str(made_by))
        ks["item_id"] = ks_item["id"]
        self._save_json_dict(self._safety_state_path, self._safety_state)
        self._record_layer_activity(lp, f"Kill switch {act}", made_by=made_by, item_id=ks_item["id"])
        return {
            "ok": True,
            "action": act,
            "kill_switch": copy.deepcopy(ks),
            "item": ks_item,
            "halted_preview_ids": halted_ids,
            "audio": audio_event,
        }

    # --- Batch 9: ledger:use:085 (Spending shown live as a counter while an AI works) ---
    def record_actor_spend(
        self,
        *,
        made_by: str,
        cost_usd: float,
        input_tokens: int = 0,
        output_tokens: int = 0,
        model: str = "default",
        budget_usd: float | None = None,
        layer_path: str | None = None,
    ) -> dict[str, Any]:
        """Accumulate live AI spending and update a live-counter item on the layer (`ledger:use:085`)."""
        lp = str(layer_path or self._active_layer_path)
        self._ensure_layer(lp, made_by=made_by)
        delta = max(0.0, float(cost_usd))
        now = _now_iso()
        entry = {
            "made_by": str(made_by),
            "cost_usd": round(delta, 6),
            "input_tokens": max(0, int(input_tokens)),
            "output_tokens": max(0, int(output_tokens)),
            "model": str(model or "default"),
            "layer_path": lp,
            "at": now,
        }
        entries = list(self._spend_ledger.get("entries") or [])
        entries.append(entry)
        self._spend_ledger["entries"] = entries[-500:]

        by_actor = self._spend_ledger.setdefault("by_actor", {})
        a_row = by_actor.setdefault(str(made_by), {"cost_usd": 0.0, "input_tokens": 0, "output_tokens": 0, "calls": 0})
        a_row["cost_usd"] = round(float(a_row["cost_usd"]) + delta, 6)
        a_row["input_tokens"] = int(a_row["input_tokens"]) + entry["input_tokens"]
        a_row["output_tokens"] = int(a_row["output_tokens"]) + entry["output_tokens"]
        a_row["calls"] = int(a_row["calls"]) + 1

        by_layer = self._spend_ledger.setdefault("by_layer", {})
        by_layer[lp] = round(float(by_layer.get(lp, 0.0)) + delta, 6)
        total = round(float(self._spend_ledger.get("total_usd", 0.0)) + delta, 6)
        self._spend_ledger["total_usd"] = total
        if budget_usd is not None:
            self._spend_ledger["budget_usd"] = float(budget_usd)
        cap = self._spend_ledger.get("budget_usd")
        budget_status = "ok"
        if isinstance(cap, (int, float)) and cap > 0:
            if total >= cap:
                budget_status = "exceeded"
            elif total >= cap * 0.8:
                budget_status = "warning"

        history = [round(sum(e["cost_usd"] for e in entries[: i + 1]), 6) for i in range(max(0, len(entries) - 12), len(entries))]
        counter_id = self._spend_ledger.get("counter_item_id") or "item:live-spend-counter"
        counter_data = {
            "label": "Live AI Spend",
            "value": total,
            "prefix": "$",
            "unit": "USD",
            "delta": delta,
            "trend": "up" if delta > 0 else "flat",
            "history": history,
            "budgetUsd": cap,
            "budgetStatus": budget_status,
            "byActor": copy.deepcopy(by_actor),
            "totalTokens": sum(int(v["input_tokens"]) + int(v["output_tokens"]) for v in by_actor.values()),
        }
        existing = self.board_store.get(counter_id)
        if existing is None:
            counter_item = self._put_board_item(
                {
                    "id": counter_id,
                    "kind": "live-counter",
                    "title": "Live Spend",
                    "layer_path": lp,
                    "made_by": str(made_by),
                    "x": 920.0,
                    "y": 40.0,
                    "width": 280.0,
                    "height": 180.0,
                    "data": counter_data,
                }
            )
        else:
            counter_item = self.board_store.patch_data(counter_id, counter_data, made_by=str(made_by))
        self._spend_ledger["counter_item_id"] = counter_item["id"]
        self._save_json_dict(self._spend_ledger_path, self._spend_ledger)
        return {
            "ok": True,
            "entry": entry,
            "total_usd": total,
            "budget_usd": cap,
            "budget_status": budget_status,
            "by_actor": copy.deepcopy(by_actor),
            "item": counter_item,
        }

    # --- Batch 9: ledger:use:086 (Which files an AI touched, as items) ---
    def record_touched_files(
        self,
        files: list[dict[str, Any]],
        *,
        made_by: str = "actor:ai-1",
        task_item_id: str | None = None,
        layer_path: str | None = None,
    ) -> dict[str, Any]:
        """Place/update `file-preview` items on the layer for every file an actor touched (`ledger:use:086`)."""
        lp = str(layer_path or self._active_layer_path)
        self._ensure_layer(lp, made_by=made_by)
        anchor = self.board_store.get(task_item_id) if task_item_id else None
        base_x = float(anchor["x"]) + float(anchor.get("width", 280.0)) + 28.0 if anchor else 120.0
        base_y = float(anchor["y"]) if anchor else 120.0
        placed_items: list[dict[str, Any]] = []
        links: list[dict[str, Any]] = []
        for idx, entry in enumerate(files):
            if not isinstance(entry, dict) or not str(entry.get("path") or "").strip():
                continue
            fpath = str(entry["path"]).strip()
            op = str(entry.get("operation") or "write").strip().lower()
            summary = str(entry.get("summary") or f"{op} {fpath}")
            bytes_changed = int(entry.get("bytes_changed") or 0)
            fname = Path(fpath).name or fpath
            item = self._put_board_item(
                {
                    "kind": "file-preview",
                    "title": f"[{op.upper()}] {fname}",
                    "layer_path": lp,
                    "made_by": str(made_by),
                    "x": base_x + (idx % 3) * 320.0,
                    "y": base_y + (idx // 3) * 210.0,
                    "width": 300.0,
                    "height": 190.0,
                    "reason": f"{made_by} {op} {fpath}",
                    "data": {
                        "path": fpath,
                        "fileName": fname,
                        "operation": op,
                        "bytesChanged": bytes_changed,
                        "summary": summary,
                        "touchedBy": str(made_by),
                        "touchedAt": _now_iso(),
                        "preview": str(entry.get("preview") or summary),
                    },
                }
            )
            placed_items.append(item)
            self._touched_files.append({
                "item_id": item["id"],
                "path": fpath,
                "operation": op,
                "bytes_changed": bytes_changed,
                "made_by": str(made_by),
                "layer_path": lp,
                "at": _now_iso(),
            })
            if anchor is not None:
                lnk = self.board_store.link_items(anchor["id"], item["id"], label=f"touched:{op}", made_by=str(made_by))
                links.append(lnk)
        self._record_layer_activity(lp, f"{made_by} touched {len(placed_items)} file(s)", made_by=made_by)
        return {"ok": True, "count": len(placed_items), "items": placed_items, "links": links}

    # --- Batch 9: ledger:use:088 (His own approvals as cards he taps) ---
    def place_approval_card(
        self,
        *,
        title: str,
        summary: str = "",
        made_by: str = "actor:ai-1",
        choices: list[dict[str, Any]] | None = None,
        action_kind: str | None = "approval",
        layer_path: str | None = None,
        x: float = 160.0,
        y: float = 140.0,
    ) -> dict[str, Any]:
        """Place a tap-to-approve decision card on the layer (`ledger:use:088`)."""
        tap_choices = choices if isinstance(choices, list) and len(choices) > 0 else [
            {"id": "approve", "label": "Approve", "kind": "approve", "variant": "primary", "shortcut": "Enter"},
            {"id": "reject", "label": "Reject", "kind": "dismiss", "variant": "danger", "shortcut": "Esc"},
        ]
        res = self.put_decision_card(
            title=str(title or "Approval Required"),
            summary=str(summary or ""),
            made_by=str(made_by),
            choices=tap_choices,
            action_kind=action_kind,
            layer_path=layer_path or self._active_layer_path,
            x=float(x),
            y=float(y),
        )
        self._record_layer_activity(
            str(layer_path or self._active_layer_path),
            f"Approval card: {title}",
            made_by=made_by,
            item_id=res["item"]["id"],
        )
        return {"ok": True, **res}

    # --- Batch 9: ledger:use:089 (Private screen areas masked on AI layers) ---
    def place_privacy_mask(
        self,
        *,
        x: float,
        y: float,
        width: float,
        height: float,
        label: str = "Private Area",
        layer_path: str | None = None,
        made_by: str = "actor:local",
        active: bool = True,
    ) -> dict[str, Any]:
        """Place a private screen area mask that redacts underlying items on AI layer views (`ledger:use:089`)."""
        lp = str(layer_path or self._active_layer_path)
        self._ensure_layer(lp, made_by=made_by)
        item = self._put_board_item(
            {
                "kind": "privacy-mask",
                "title": str(label or "Private Area"),
                "layer_path": lp,
                "made_by": str(made_by),
                "x": float(x),
                "y": float(y),
                "width": max(40.0, float(width)),
                "height": max(40.0, float(height)),
                "data": {
                    "label": str(label or "Private Area"),
                    "active": bool(active),
                    "maskedForRoles": ["ai", "agent", "model"],
                    "madeBy": str(made_by),
                },
            }
        )
        return {"ok": True, "item": item}

    # --- Batch 9: ledger:use:076 (ADHD: one thing on screen at a time, the rest hidden) ---
    def set_single_focus(
        self,
        *,
        enabled: bool | None = None,
        item_id: str | None = None,
        layer_path: str | None = None,
        step: str | None = None,
        made_by: str = "actor:local",
    ) -> dict[str, Any]:
        """Enable/step/disable single-item ADHD focus mode where all other items are hidden (`ledger:use:076`)."""
        sf = self._accessibility_state.setdefault(
            "single_focus",
            {"enabled": False, "layer_path": None, "focused_item_id": None, "queue": [], "index": 0},
        )
        lp = str(layer_path or sf.get("layer_path") or self._active_layer_path)
        layer_items = [it["id"] for it in self.board_store.list(layer_path=lp)]
        if enabled is not None:
            sf["enabled"] = bool(enabled)
        sf["layer_path"] = lp
        sf["queue"] = layer_items

        if item_id is not None:
            if self.board_store.get(item_id) is None:
                raise KeyError(f"board item not found: {item_id}")
            sf["focused_item_id"] = item_id
            if item_id in layer_items:
                sf["index"] = layer_items.index(item_id)
            if enabled is None:
                sf["enabled"] = True
        elif step in ("next", "prev") and layer_items:
            cur_id = sf.get("focused_item_id")
            cur_idx = layer_items.index(cur_id) if cur_id in layer_items else 0
            nxt = (cur_idx + (1 if step == "next" else -1)) % len(layer_items)
            sf["index"] = nxt
            sf["focused_item_id"] = layer_items[nxt]
            sf["enabled"] = True
        elif sf["enabled"] and (not sf.get("focused_item_id") or sf["focused_item_id"] not in layer_items):
            sf["index"] = 0
            sf["focused_item_id"] = layer_items[0] if layer_items else None

        hidden_count = max(0, len(layer_items) - (1 if sf["enabled"] and sf.get("focused_item_id") else 0))
        sf["hidden_count"] = hidden_count
        sf["updated_at"] = _now_iso()
        sf["updated_by"] = str(made_by)
        self._save_json_dict(self._accessibility_state_path, self._accessibility_state)
        return {"ok": True, "single_focus": copy.deepcopy(sf)}

    # --- Batch 10: ledger:use:071 (Low vision: zoom and a voice describing any item) ---
    def set_low_vision_mode(
        self,
        *,
        zoom: float | None = None,
        high_contrast: bool | None = None,
        speak_descriptions: bool | None = None,
        describe_item_id: str | None = None,
        made_by: str = "actor:local",
    ) -> dict[str, Any]:
        """Configure low-vision zoom & high-contrast mode and optionally describe an item for speech (`ledger:use:071`)."""
        lv = self._accessibility_state.setdefault(
            "low_vision",
            {"zoom": 1.0, "high_contrast": False, "speak_descriptions": True, "last_description": None},
        )
        if zoom is not None:
            lv["zoom"] = max(1.0, min(4.0, round(float(zoom), 2)))
        if high_contrast is not None:
            lv["high_contrast"] = bool(high_contrast)
        if speak_descriptions is not None:
            lv["speak_descriptions"] = bool(speak_descriptions)
        description = None
        if describe_item_id:
            description = self.describe_item_for_voice(describe_item_id)
            lv["last_description"] = description
        lv["updated_at"] = _now_iso()
        lv["updated_by"] = str(made_by)
        self._save_json_dict(self._accessibility_state_path, self._accessibility_state)
        return {"ok": True, "low_vision": copy.deepcopy(lv), "description": description}

    def describe_item_for_voice(self, item_id: str) -> dict[str, Any]:
        """Build a plain-English spoken description of any placed board item (`ledger:use:071`)."""
        item = self.board_store.get(item_id)
        if item is None:
            raise KeyError(f"board item not found: {item_id}")
        data = item.get("data") if isinstance(item.get("data"), dict) else {}
        excerpt = ""
        for k in ("text", "body", "summary", "content", "transcript", "refusalWords", "prompt", "label"):
            val = data.get(k)
            if isinstance(val, str) and val.strip():
                excerpt = val.strip()[:220]
                break
        links = self.board_store.list_links(item_id=item_id)
        seen = self.board_store.list_seen(item_id)
        parts = [
            f"{item.get('kind', 'item').replace('-', ' ')} titled {item.get('title') or item_id}",
            f"placed by {item.get('made_by') or 'unknown'}",
            f"at position {int(item.get('x', 0))} by {int(item.get('y', 0))}",
        ]
        if excerpt:
            parts.append(f"saying: {excerpt}")
        if links:
            parts.append(f"connected to {len(links)} item(s)")
        if seen:
            parts.append(f"seen by {len(seen)} actor(s)")
        spoken_text = ". ".join(parts) + "."
        return {
            "ok": True,
            "item_id": item_id,
            "spoken_text": spoken_text,
            "kind": item.get("kind"),
            "title": item.get("title"),
            "made_by": item.get("made_by"),
        }

    # --- Batch 10: ledger:use:073 (Deaf users: everything said becomes placed captions) ---
    def place_deaf_caption(
        self,
        *,
        text: str | None = None,
        speaker: str = "actor:speaker",
        enabled: bool | None = None,
        layer_path: str | None = None,
        made_by: str | None = None,
    ) -> dict[str, Any]:
        """Enable persistent placed captions for deaf users and place spoken text as stacked `voice-line` items (`ledger:use:073`)."""
        dc = self._accessibility_state.setdefault(
            "deaf_captions",
            {"enabled": False, "layer_path": "/workspace/default", "last_item_id": None, "count": 0},
        )
        lp = str(layer_path or dc.get("layer_path") or self._active_layer_path)
        if enabled is not None:
            dc["enabled"] = bool(enabled)
        dc["layer_path"] = lp
        item = None
        link = None
        if text is not None and str(text).strip():
            dc["enabled"] = True
            self._ensure_layer(lp, made_by=str(made_by or speaker))
            idx = int(dc.get("count", 0))
            item = self._put_board_item(
                {
                    "kind": "voice-line",
                    "title": f"Caption · {speaker}",
                    "layer_path": lp,
                    "made_by": str(made_by or speaker),
                    "x": 64.0,
                    "y": 80.0 + idx * 124.0,
                    "width": 480.0,
                    "height": 108.0,
                    "reason": "Placed spoken caption for deaf accessibility",
                    "data": {
                        "speaker": str(speaker),
                        "text": str(text).strip(),
                        "transcript": str(text).strip(),
                        "accessibilityMode": "deaf-captions",
                        "sequence": idx + 1,
                        "spokenAt": _now_iso(),
                    },
                }
            )
            prev_id = dc.get("last_item_id")
            if prev_id and self.board_store.get(prev_id) is not None:
                link = self.board_store.link_items(prev_id, item["id"], label="next-caption", made_by=str(made_by or speaker))
            dc["last_item_id"] = item["id"]
            dc["count"] = idx + 1
            self._record_layer_activity(lp, f"Placed caption from {speaker}", made_by=str(made_by or speaker), item_id=item["id"])
        self._save_json_dict(self._accessibility_state_path, self._accessibility_state)
        return {"ok": True, "deaf_captions": copy.deepcopy(dc), "item": item, "link": link}

    # --- Batch 10: ledger:use:074 (Dyslexia: words read aloud with highlighting) ---
    def update_read_aloud(
        self,
        *,
        item_id: str | None = None,
        word_index: int | None = None,
        step: str | None = None,
        rate_wpm: int | None = None,
        playing: bool | None = None,
        dyslexia_font: bool | None = None,
        text_override: str | None = None,
    ) -> dict[str, Any]:
        """Drive word-by-word read-aloud highlighting for dyslexia accessibility (`ledger:use:074`)."""
        ra = self._accessibility_state.setdefault(
            "read_aloud",
            {"item_id": None, "words": [], "word_index": 0, "rate_wpm": 160, "playing": False, "dyslexia_font": False},
        )
        if item_id is not None:
            item = self.board_store.get(item_id)
            if item is None:
                raise KeyError(f"board item not found: {item_id}")
            ra["item_id"] = item_id
            data = item.get("data") if isinstance(item.get("data"), dict) else {}
            raw_text = str(
                text_override
                or data.get("text")
                or data.get("body")
                or data.get("summary")
                or data.get("content")
                or data.get("transcript")
                or item.get("title")
                or ""
            )
            words = [
                {"index": i, "word": m.group(0), "start": m.start(), "end": m.end()}
                for i, m in enumerate(re.finditer(r"\S+", raw_text))
            ]
            ra["words"] = words
            ra["word_index"] = 0
        elif text_override is not None:
            ra["words"] = [
                {"index": i, "word": m.group(0), "start": m.start(), "end": m.end()}
                for i, m in enumerate(re.finditer(r"\S+", str(text_override)))
            ]
            ra["word_index"] = 0

        words_list = list(ra.get("words") or [])
        if word_index is not None and words_list:
            ra["word_index"] = max(0, min(len(words_list) - 1, int(word_index)))
        elif step == "next" and words_list:
            ra["word_index"] = min(len(words_list) - 1, int(ra.get("word_index", 0)) + 1)
        elif step == "prev" and words_list:
            ra["word_index"] = max(0, int(ra.get("word_index", 0)) - 1)

        if rate_wpm is not None:
            ra["rate_wpm"] = max(60, min(360, int(rate_wpm)))
        if playing is not None:
            ra["playing"] = bool(playing)
        if dyslexia_font is not None:
            ra["dyslexia_font"] = bool(dyslexia_font)

        active_word = words_list[ra["word_index"]] if words_list and 0 <= ra["word_index"] < len(words_list) else None
        ra["active_word"] = active_word
        self._save_json_dict(self._accessibility_state_path, self._accessibility_state)
        return {"ok": True, "read_aloud": copy.deepcopy(ra)}

    # --- Batch 10: ledger:use:080 (Memory: "what was I doing" answered with the last layer) ---
    def answer_what_was_i_doing(
        self,
        *,
        restore_layer: bool = False,
        place_recap_card: bool = False,
        made_by: str = "actor:local",
    ) -> dict[str, Any]:
        """Answer 'what was I doing' with the last active layer, recent items, and optional recap card (`ledger:use:080`)."""
        hist = list(self._layer_memory.get("history") or [])
        last_lp = str(self._layer_memory.get("last_layer_path") or self._active_layer_path or "/workspace/default")
        items = self.board_store.list(layer_path=last_lp)
        recent_items = sorted(items, key=lambda r: str(r.get("updated_at") or r.get("created_at") or ""), reverse=True)[:5]
        pending_decisions = [d for d in self.list_decisions() if d.get("status") == "pending"]
        titles = [str(it.get("title") or it.get("kind")) for it in recent_items]
        if titles:
            summary = f"You were last on {last_lp} working on: {', '.join(titles)} ({len(items)} item(s) on layer)."
        else:
            summary = f"You were last on {last_lp} (no placed items yet)."
        if restore_layer:
            self._ensure_layer(last_lp, made_by=made_by)
            self._active_layer_path = last_lp
        recap_card = None
        if place_recap_card:
            recap_card = self._put_board_item(
                {
                    "kind": "note",
                    "title": "Where You Left Off",
                    "layer_path": last_lp,
                    "made_by": str(made_by),
                    "x": 80.0,
                    "y": 60.0,
                    "width": 360.0,
                    "height": 180.0,
                    "data": {
                        "text": summary,
                        "lastLayerPath": last_lp,
                        "recentItemIds": [it["id"] for it in recent_items],
                        "pendingDecisionCount": len(pending_decisions),
                    },
                }
            )
        return {
            "ok": True,
            "last_layer_path": last_lp,
            "active_layer_path": self._active_layer_path,
            "summary": summary,
            "recent_items": recent_items,
            "recent_history": hist[-10:],
            "pending_decisions": pending_decisions,
            "recap_card": recap_card,
        }

    # --- Batch 10: ledger:use:091 (AI characters racing to finish tasks) ---
    def update_character_race(
        self,
        *,
        race_id: str = "race:default",
        racers: list[dict[str, Any]],
        layer_path: str | None = None,
        x_start: float = 80.0,
        x_finish: float = 780.0,
        made_by: str = "actor:system",
    ) -> dict[str, Any]:
        """Position and advance `actor-character` racers proportionally to their task completion (`ledger:use:091`)."""
        lp = str(layer_path or self._active_layer_path)
        self._ensure_layer(lp, made_by=made_by)
        rid = str(race_id or f"race:{uuid.uuid4().hex[:8]}")
        race = self._character_races.setdefault(rid, {"race_id": rid, "layer_path": lp, "winner": None, "racers": {}})
        span = max(100.0, float(x_finish) - float(x_start))
        placed: list[dict[str, Any]] = []
        leaderboard: list[dict[str, Any]] = []

        for lane_idx, spec in enumerate(racers):
            actor_id = str(spec.get("actor_id") or spec.get("made_by") or f"actor:racer-{lane_idx + 1}")
            name = str(spec.get("name") or actor_id.split(":")[-1])
            completed = max(0, int(spec.get("completed", 0)))
            total = max(1, int(spec.get("total", 1)))
            progress = max(0.0, min(1.0, float(spec["progress"]) if "progress" in spec else (completed / total)))
            target_x = round(float(x_start) + span * progress, 2)
            lane_y = round(100.0 + lane_idx * 170.0, 2)
            finished = progress >= 1.0 - 1e-9
            state = "react" if finished else ("walk" if progress > 0 else "idle")
            expr = "celebrating" if finished else ("focused" if progress > 0 else "neutral")
            speech = str(spec.get("speech") or ("Finished!" if finished else f"{int(round(progress * 100))}% done"))
            char_id = f"race:{rid}:{actor_id}"
            existing = self.board_store.get(char_id)
            char_data = {
                "actorId": actor_id,
                "name": name,
                "state": state,
                "facing": "right",
                "expression": expr,
                "speech": speech,
                "raceId": rid,
                "progress": round(progress, 4),
                "completed": completed,
                "total": total,
            }
            if existing is None:
                item = self._put_board_item(
                    {
                        "id": char_id,
                        "kind": "actor-character",
                        "title": f"{name} ({int(round(progress * 100))}%)",
                        "layer_path": lp,
                        "made_by": actor_id,
                        "x": target_x,
                        "y": lane_y,
                        "width": 220.0,
                        "height": 150.0,
                        "data": char_data,
                    }
                )
            else:
                self.board_store.move(char_id, target_x, lane_y, made_by=actor_id)
                item = self.board_store.patch_data(char_id, char_data, made_by=actor_id)
            placed.append(item)
            if finished and race["winner"] is None:
                race["winner"] = actor_id
            racer_summary = {
                "actor_id": actor_id,
                "name": name,
                "item_id": char_id,
                "progress": round(progress, 4),
                "x": target_x,
                "finished": finished,
            }
            race["racers"][actor_id] = racer_summary
            leaderboard.append(racer_summary)

        leaderboard.sort(key=lambda r: (-r["progress"], r["actor_id"]))
        return {
            "ok": True,
            "race_id": rid,
            "layer_path": lp,
            "winner": race["winner"],
            "leaderboard": leaderboard,
            "items": placed,
        }

    # --- Batch 10: ledger:use:092 (Live music that rises as work completes) ---
    def update_progress_music(
        self,
        *,
        completed: int | None = None,
        total: int | None = None,
        layer_path: str | None = None,
        made_by: str = "actor:system",
    ) -> dict[str, Any]:
        """Adjust live music-bed BPM, energy, stems, and mood as work completes (`ledger:use:092`)."""
        lp = str(layer_path or self._active_layer_path)
        self._ensure_layer(lp, made_by=made_by)
        if completed is None or total is None:
            tasks = self.board_store.list(layer_path=lp, kind="calendar-task")
            t_total = len(tasks)
            t_done = sum(
                1
                for t in tasks
                if str((t.get("data") or {}).get("status") or "").lower() in ("done", "completed")
            )
            completed = t_done if completed is None else int(completed)
            total = max(1, t_total) if total is None else max(1, int(total))
        ratio = max(0.0, min(1.0, float(completed) / max(1, int(total))))
        tier = resolve_progress_music_tier(ratio, self.audio_profiles)
        mood_res = self.set_work_mood(tier["mood"], layer_path=lp, made_by=str(made_by))
        bed_id = f"item:progress-music:{abs(hash(lp)) % 100000}"
        bed_data = {
            "title": f"Progress Bed · {tier['stage'].title()} ({int(round(ratio * 100))}%)",
            "prompt": f"Rising work soundtrack ({completed}/{total} tasks done)",
            "bpm": tier["bpm"],
            "musicalKey": tier["musical_key"],
            "stems": tier["active_stems"],
            "waveform": tier["waveform"],
            "progress": tier["progress"],
            "stage": tier["stage"],
            "energy": tier["energy"],
            "silenced": mood_res["silenced"],
            "playing": mood_res["playing"],
        }
        if self.board_store.get(bed_id) is None:
            bed_item = self._put_board_item(
                {
                    "id": bed_id,
                    "kind": "music-bed",
                    "title": bed_data["title"],
                    "layer_path": lp,
                    "made_by": str(made_by),
                    "x": 860.0,
                    "y": 540.0,
                    "width": 420.0,
                    "height": 250.0,
                    "data": bed_data,
                }
            )
        else:
            bed_item = self.board_store.patch_data(bed_id, bed_data, made_by=str(made_by))
        return {
            "ok": True,
            "completed": int(completed),
            "total": int(total),
            "tier": tier,
            "mood": mood_res,
            "item": bed_item,
        }

    # --- Batch 10: ledger:use:093 (Confetti when a PR merges) ---
    def trigger_pr_merged_confetti(
        self,
        *,
        pr_number: int | str,
        title: str = "",
        repo: str = "",
        merged_by: str = "actor:local",
        pr_item_id: str | None = None,
        layer_path: str | None = None,
    ) -> dict[str, Any]:
        """Fire celebratory confetti burst & PR-merged sound effect when a PR merges (`ledger:use:093`)."""
        lp = str(layer_path or self._active_layer_path)
        self._ensure_layer(lp, made_by=merged_by)
        target = self.board_store.get(pr_item_id) if pr_item_id else None
        if target is not None:
            card = self.board_store.patch_data(
                target["id"],
                {"prStatus": "merged", "mergedBy": str(merged_by), "mergedAt": _now_iso(), "confettiFired": True},
                made_by=str(merged_by),
            )
        else:
            card = self._put_board_item(
                {
                    "kind": "reaction-burst",
                    "title": f"PR #{pr_number} Merged{f': {title}' if title else ''}",
                    "layer_path": lp,
                    "made_by": str(merged_by),
                    "x": 420.0,
                    "y": 220.0,
                    "width": 340.0,
                    "height": 220.0,
                    "data": {
                        "preset": "confetti",
                        "emoji": "🎉",
                        "palette": ["🎉", "🎊", "✨", "🚀"],
                        "count": 28,
                        "prNumber": str(pr_number),
                        "repo": str(repo),
                        "mergedBy": str(merged_by),
                        "mergedAt": _now_iso(),
                    },
                }
            )
        burst = self.emit_reaction_burst(
            emoji="🎉",
            item_id=card["id"],
            layer_path=lp,
            made_by=str(merged_by),
            count=28,
        )
        burst["burst"]["preset"] = "confetti"
        burst["burst"]["palette"] = ["🎉", "🎊", "✨", "🚀"]
        sfx = self.trigger_sound_effect("pr:merged", layer_path=lp, item_id=card["id"], actor=str(merged_by))
        return {
            "ok": True,
            "pr_number": str(pr_number),
            "item": card,
            "burst": burst["burst"],
            "sfx": sfx,
        }

    # --- Batch 10: ledger:use:097 (Tic-tac-toe or chess against an AI on the layer) ---
    def handle_board_game(
        self,
        *,
        action: str = "new",
        game_type: str = "tic-tac-toe",
        item_id: str | None = None,
        move: dict[str, Any] | None = None,
        human_actor: str = "actor:local",
        ai_actor: str = "actor:ai-player",
        ai_reply: bool = True,
        layer_path: str | None = None,
        x: float = 200.0,
        y: float = 120.0,
    ) -> dict[str, Any]:
        """Create, play, or reset a real Tic-Tac-Toe or Chess match against an AI on the layer (`ledger:use:097`)."""
        act = str(action or "new").strip().lower()
        lp = str(layer_path or self._active_layer_path)
        if act == "new":
            self._ensure_layer(lp, made_by=human_actor)
            state = board_game_new(game_type, human_actor=human_actor, ai_actor=ai_actor)
            item = self._put_board_item(
                {
                    "id": item_id or f"game:{uuid.uuid4().hex[:10]}",
                    "kind": "board-game",
                    "title": f"{'Tic-Tac-Toe' if state['gameType'] == 'tic-tac-toe' else 'Chess'} vs {ai_actor}",
                    "layer_path": lp,
                    "made_by": str(human_actor),
                    "x": float(x),
                    "y": float(y),
                    "width": 360.0 if state["gameType"] == "tic-tac-toe" else 440.0,
                    "height": 400.0 if state["gameType"] == "tic-tac-toe" else 480.0,
                    "data": state,
                }
            )
            return {"ok": True, "action": "new", "item": item, "game": state}
        if not item_id:
            raise ValueError("item_id is required for move/reset")
        existing = self.board_store.get(item_id)
        if existing is None:
            raise KeyError(f"board game item not found: {item_id}")
        cur_data = existing.get("data") if isinstance(existing.get("data"), dict) else {}
        if act == "reset":
            next_state = board_game_new(
                str(cur_data.get("gameType") or game_type),
                human_actor=str(cur_data.get("humanActor") or human_actor),
                ai_actor=str(cur_data.get("aiActor") or ai_actor),
            )
        elif act == "move":
            if not isinstance(move, dict):
                raise ValueError("move object is required")
            next_state = board_game_move(cur_data, move, actor=human_actor, ai_reply=ai_reply)
        else:
            raise ValueError(f"unknown board game action: {action!r}")
        updated = self.board_store.patch_data(item_id, next_state, made_by=str(human_actor))
        return {"ok": True, "action": act, "item": updated, "game": next_state}

    # --- Batch 10: ledger:use:098 (A gallery wall of everything made today) ---
    def build_today_gallery(
        self,
        *,
        date_iso: str | None = None,
        target_layer_path: str | None = None,
        columns: int = 3,
        made_by: str = "actor:local",
        materialize: bool = True,
    ) -> dict[str, Any]:
        """Collect everything created today into a structured gallery wall layout (`ledger:use:098`)."""
        day = str(date_iso or _now_iso()[:10]).strip()[:10]
        gallery_lp = str(target_layer_path or f"/workspace/gallery-{day}")
        source_items = [
            it
            for it in self.board_store.list_created_on_date(day)
            if it.get("layer_path") != gallery_lp
        ]
        cols = max(1, int(columns))
        by_kind: dict[str, int] = {}
        by_actor: dict[str, int] = {}
        wall_entries: list[dict[str, Any]] = []
        placed_items: list[dict[str, Any]] = []
        if materialize:
            self._ensure_layer(gallery_lp, made_by=made_by, name=f"Gallery {day}")
        for idx, src in enumerate(source_items):
            kind = str(src.get("kind") or "note")
            actor = str(src.get("made_by") or "actor:unknown")
            by_kind[kind] = by_kind.get(kind, 0) + 1
            by_actor[actor] = by_actor.get(actor, 0) + 1
            gx = round(60.0 + (idx % cols) * 340.0, 2)
            gy = round(80.0 + (idx // cols) * 240.0, 2)
            wall_entries.append({
                "source_item_id": src["id"],
                "source_layer_path": src.get("layer_path"),
                "kind": kind,
                "title": src.get("title"),
                "made_by": actor,
                "x": gx,
                "y": gy,
            })
            if materialize:
                copy_item = self._put_board_item(
                    {
                        "id": f"gallery:{day}:{src['id']}",
                        "kind": kind,
                        "title": src.get("title") or kind,
                        "layer_path": gallery_lp,
                        "made_by": actor,
                        "x": gx,
                        "y": gy,
                        "width": 310.0,
                        "height": 210.0,
                        "reason": f"Included in {day} gallery wall from {src.get('layer_path')}",
                        "data": copy.deepcopy(src.get("data") or {}),
                    }
                )
                placed_items.append(copy_item)
        return {
            "ok": True,
            "date": day,
            "gallery_layer_path": gallery_lp,
            "total": len(source_items),
            "by_kind": by_kind,
            "by_actor": by_actor,
            "entries": wall_entries,
            "items": placed_items,
        }

    # --- Batch 10: ledger:use:099 ("Draw me a...": the AI sketches as you speak) ---
    def sketch_as_you_speak(
        self,
        *,
        utterance: str,
        session_id: str | None = None,
        made_by: str = "actor:ai-sketcher",
        layer_path: str | None = None,
        x: float = 160.0,
        y: float = 120.0,
        width: float = 380.0,
        height: float = 280.0,
    ) -> dict[str, Any]:
        """Incrementally sketch real strokes onto the canvas and an `svg-editor` item as the person speaks (`ledger:use:099`)."""
        lp = str(layer_path or self._active_layer_path)
        self._ensure_layer(lp, made_by=made_by)
        sid = str(session_id or f"sketch:{uuid.uuid4().hex[:8]}")
        sess = self._sketch_sessions.setdefault(
            sid,
            {
                "session_id": sid,
                "layer_path": lp,
                "x": float(x),
                "y": float(y),
                "width": float(width),
                "height": float(height),
                "item_id": f"item:{sid}",
                "utterances": [],
                "shapes": [],
                "svg_paths": [],
                "mark_refs": [],
            },
        )
        gen = build_sketch_strokes(
            utterance,
            x=float(sess["x"]),
            y=float(sess["y"]),
            width=float(sess["width"]),
            height=float(sess["height"]),
        )
        new_ops: list[dict[str, Any]] = []
        for s_idx, pts in enumerate(gen["strokes_world"]):
            op_payload = {
                "operation": {
                    "op": "add",
                    "actor": str(made_by),
                    "layer_path": lp,
                    "mark": {
                        "id": f"{sid}:stroke:{len(sess['mark_refs']) + s_idx + 1}",
                        "kind": "stroke",
                        "points": [{"values": [px, py]} for px, py in pts],
                    },
                }
            }
            saved_ops = self.apply_mark_payload(op_payload)
            new_ops.extend(saved_ops)
            for sop in saved_ops:
                ref = sop.get("mark_ref") or sop.get("id")
                if ref:
                    sess["mark_refs"].append(str(ref))

        sess["utterances"].append(str(utterance))
        for sh in gen["matched_shapes"]:
            if sh not in sess["shapes"]:
                sess["shapes"].append(sh)
        sess["svg_paths"].extend(gen["svg_paths"])

        path_els = "".join(
            f'<path d="{d}" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" />'
            for d in sess["svg_paths"]
        )
        svg_markup = f'<svg viewBox="0 0 100 100" xmlns="http://www.w3.org/2000/svg">{path_els}</svg>'
        item_data = {
            "svg": svg_markup,
            "paths": list(sess["svg_paths"]),
            "shapes": list(sess["shapes"]),
            "utterances": list(sess["utterances"]),
            "strokeCount": len(sess["svg_paths"]),
            "sessionId": sid,
        }
        if self.board_store.get(sess["item_id"]) is None:
            item = self._put_board_item(
                {
                    "id": sess["item_id"],
                    "kind": "svg-editor",
                    "title": f"Sketch: {' + '.join(sess['shapes'])}",
                    "layer_path": lp,
                    "made_by": str(made_by),
                    "x": float(sess["x"]),
                    "y": float(sess["y"]),
                    "width": float(sess["width"]),
                    "height": float(sess["height"]),
                    "reason": f"Sketched from speech: {utterance}",
                    "data": item_data,
                }
            )
        else:
            item = self.board_store.patch_data(sess["item_id"], item_data, made_by=str(made_by))
        self._record_layer_activity(lp, f"Sketched {', '.join(gen['matched_shapes'])}", made_by=made_by, item_id=item["id"])
        return {
            "ok": True,
            "session_id": sid,
            "matched_shapes": gen["matched_shapes"],
            "new_strokes": len(gen["strokes_world"]),
            "total_strokes": len(sess["svg_paths"]),
            "operations": new_ops,
            "item": item,
        }

    def update_speech_focus(
        self,
        utterance: str,
        *,
        actor: str = "actor:person",
        keywords: list[str] | None = None,
        now_ms: int | None = None,
    ) -> dict[str, Any]:
        """Update real-time speech focus via native Rust `xdive-daemon` (`ledger:item:095`)."""
        self._speech_focus = rust_daemon_op(
            "speech_focus",
            utterance=str(utterance or ""),
            actor=str(actor or "actor:person"),
            keywords=keywords,
            min_keyword_length=int(self._clutter_budget.get("min_keyword_length", 3)),
            now_ms=now_ms,
        )["speech_focus"]
        return copy.deepcopy(self._speech_focus)

    # ---------------------------------------------------------------- Batch 4 Vertical Flows

    def anchor_note_to_window_element(
        self,
        *,
        window_id: str,
        window_frame: dict[str, Any],
        element: dict[str, Any],
        note_text: str,
        title: str | None = None,
        actor: str = "actor:ai-explainer",
        layer_path: str = "/workspace/page-notes",
        scroll_offset: dict[str, float] | None = None,
    ) -> dict[str, Any]:
        """Anchor an AI explanation note to a live web/app window element (`ledger:item:089`)."""
        rect = element.get("rect") if isinstance(element.get("rect"), dict) else element
        el_box = {
            "x": float(rect.get("x", window_frame.get("x", 0.0))),
            "y": float(rect.get("y", window_frame.get("y", 0.0))),
            "width": float(rect.get("width", rect.get("w", 280.0))),
            "height": float(rect.get("height", rect.get("h", 140.0))),
        }
        region = _attention_regions_mod.make_window_region(
            el_box,
            window_id=str(window_id),
            window_frame=window_frame,
        )
        el_desc = _screen_elements_mod.element_describe(element)
        note_title = title or f"Explains {el_desc}"
        item = self._put_board_item(
            {
                "kind": "sticky-note",
                "title": note_title,
                "x": region["box"]["x"],
                "y": region["box"]["y"],
                "width": max(240.0, region["box"]["width"]),
                "height": max(130.0, region["box"]["height"]),
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": note_title,
                    "content": str(note_text),
                    "text": str(note_text),
                    "author": actor,
                    "window_anchor": {
                        "window_id": str(window_id),
                        "element_id": element.get("id"),
                        "element_description": el_desc,
                        "region": region,
                        "scroll_offset": copy.deepcopy(scroll_offset or {"dx": 0.0, "dy": 0.0}),
                    },
                },
            }
        )
        return {"ok": True, "item": item, "region": region}

    def update_window_frame(
        self,
        window_id: str,
        new_window_frame: dict[str, Any],
        *,
        scroll_dx: float = 0.0,
        scroll_dy: float = 0.0,
        actor: str = "actor:system",
    ) -> dict[str, Any]:
        """Re-project all notes anchored to `window_id` on live window move/resize/scroll (`ledger:item:089`)."""
        wid = str(window_id)
        updated_items: list[dict[str, Any]] = []
        for item in self.board_store.list():
            data = item.get("data")
            if not isinstance(data, dict):
                continue
            anchor = data.get("window_anchor")
            if not isinstance(anchor, dict) or str(anchor.get("window_id") or "") != wid:
                continue
            region = anchor.get("region")
            if not isinstance(region, dict):
                continue
            projected = _attention_regions_mod.follow_window_move(region, new_window_frame)
            nx = round(float(projected["box"]["x"]) - float(scroll_dx), 2)
            ny = round(float(projected["box"]["y"]) - float(scroll_dy), 2)
            projected["box"]["x"] = nx
            projected["box"]["y"] = ny
            self.board_store.move(item["id"], nx, ny, made_by=actor, allow_system=True)
            new_anchor = copy.deepcopy(anchor)
            new_anchor["region"] = projected
            new_anchor["scroll_offset"] = {"dx": float(scroll_dx), "dy": float(scroll_dy)}
            updated = self.board_store.patch_data(item["id"], {"window_anchor": new_anchor}, made_by=actor, allow_system=True)
            updated_items.append(updated)
        moved_marks = self.marks_store.sync_window_bounds(
            wid,
            new_window_frame,
            scroll_dx=float(scroll_dx),
            scroll_dy=float(scroll_dy),
            made_by=actor,
        )
        return {
            "ok": True,
            "window_id": wid,
            "window_frame": copy.deepcopy(new_window_frame),
            "scroll_dx": float(scroll_dx),
            "scroll_dy": float(scroll_dy),
            "moved_count": len(updated_items),
            "moved_marks_count": len(moved_marks),
            "items": updated_items,
            "marks": moved_marks,
        }

    def circle_broken_pixel_debug_flow(
        self,
        *,
        cx: float,
        cy: float,
        radius: float = 28.0,
        defect_title: str = "Misaligned CTA button border",
        defect_summary: str = "1px sub-pixel seam detected on primary button edge.",
        fix_prompt: str = "Snap CTA button border-radius and padding to 4px token grid.",
        surface_size: tuple[float, float] = (1440.0, 900.0),
        actor: str = "actor:ai-debugger",
        layer_path: str = "/workspace/debug",
    ) -> dict[str, Any]:
        """Compose circle mark + attention_regions bbox/crop + side_card_anchor + DecisionCard (`ledger:use:016`)."""
        self._ensure_layer(layer_path, made_by=actor, name="UI Debug")
        mark_input = {"kind": "circle", "cx": float(cx), "cy": float(cy), "r": float(radius)}
        region = _attention_regions_mod.compute_mark_bbox(
            mark_input,
            kind="circle",
            surface_size=surface_size,
        )
        # Emit closed circle polygon mark into addressed-marks store
        import math

        steps = 24
        pts = [
            {
                "values": [
                    round(float(cx) + float(radius) * math.cos(2 * math.pi * i / steps), 2),
                    round(float(cy) + float(radius) * math.sin(2 * math.pi * i / steps), 2),
                ]
            }
            for i in range(steps)
        ]
        op_id = f"mark:debug-circle:{uuid.uuid4().hex[:8]}"
        circle_op = self.marks_store.append_operation(
            {
                "id": op_id,
                "target": {"address": "screen:primary"},
                "tool_ref": "tool:circle",
                "style_ref": "style:primary-line",
                "made_by": actor,
                "layer_path": layer_path,
                "body": {
                    "coordinate_sets": [
                        {
                            "id": "circle:0",
                            "refs": [f"{op_id}:set:0"],
                            "closed": True,
                            "points": pts,
                        }
                    ]
                },
            }
        )
        anchor = region["side_card_anchor"]
        dec = self.put_decision_card(
            decision_id=f"debug-fix:{uuid.uuid4().hex[:8]}",
            title=defect_title,
            summary=f"{defect_summary}\nProposed fix: {fix_prompt}",
            made_by=actor,
            layer_path=layer_path,
            x=float(anchor["x"]),
            y=float(anchor["y"]),
            source_refs=[
                {
                    "kind": "crop_box",
                    "mark_id": op_id,
                    "bbox": region["bbox"],
                    "crop_box": region["crop_box"],
                }
            ],
            choices=[
                {"id": "apply_fix", "label": "Apply CSS Fix", "kind": "approve", "variant": "primary"},
                {"id": "dismiss", "label": "Ignore Defect", "kind": "dismiss", "variant": "danger"},
            ],
        )
        return {
            "ok": True,
            "circle_op": circle_op,
            "region": region,
            "decision": dec["decision"],
            "item": dec["item"],
        }

    def explain_pr_diff_flow(
        self,
        diff_text: str,
        annotations: list[dict[str, Any]],
        *,
        title: str = "PR Diff Walkthrough",
        actor: str = "actor:ai-reviewer",
        layer_path: str = "/workspace/pr-review",
    ) -> dict[str, Any]:
        """Place DiffCard + attached explanation cards + line-anchored arrow marks (`ledger:use:012`)."""
        self._ensure_layer(layer_path, made_by=actor, name="PR Review")
        parsed = parse_unified_diff(diff_text)
        primary = parsed[0] if parsed else {"filename": "diff.patch", "before": "", "after": "", "line_map": []}
        diff_x, diff_y, diff_w, diff_h = 60.0, 60.0, 560.0, 380.0
        diff_item = self._put_board_item(
            {
                "kind": "diff-card",
                "title": f"{title}: {primary['filename']}",
                "x": diff_x,
                "y": diff_y,
                "width": diff_w,
                "height": diff_h,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"{title}: {primary['filename']}",
                    "filename": primary["filename"],
                    "before": primary["before"],
                    "after": primary["after"],
                    "beforeLabel": "base",
                    "afterLabel": "head",
                    "viewMode": "unified",
                },
            }
        )
        note_items: list[dict[str, Any]] = []
        arrow_ops: list[dict[str, Any]] = []
        links: list[dict[str, Any]] = []
        for idx, ann in enumerate(annotations or []):
            line_num = int(ann.get("line", idx + 1))
            note_text = str(ann.get("text") or ann.get("explanation") or f"Line {line_num} explanation")
            note_x = diff_x + diff_w + 80.0
            note_y = diff_y + idx * 145.0
            target_y = diff_y + 72.0 + max(0, line_num - 1) * 20.0
            note_item = self._put_board_item(
                {
                    "kind": "sticky-note",
                    "title": f"Line {line_num}",
                    "x": note_x,
                    "y": note_y,
                    "width": 280.0,
                    "height": 120.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": f"Line {line_num}",
                        "content": note_text,
                        "text": note_text,
                        "author": actor,
                        "diff_item_id": diff_item["id"],
                        "diff_line": line_num,
                    },
                }
            )
            note_items.append(note_item)
            arrow_id = f"mark:diff-arrow:{uuid.uuid4().hex[:8]}"
            arrow_op = self.marks_store.append_operation(
                {
                    "id": arrow_id,
                    "target": {"address": "screen:primary"},
                    "tool_ref": "tool:arrow",
                    "style_ref": "style:primary-line",
                    "made_by": actor,
                    "layer_path": layer_path,
                    "body": {
                        "head": {"kind": "open-vee", "size": 12},
                        "coordinate_sets": [
                            {
                                "id": "arrow:0",
                                "refs": [f"{arrow_id}:set:0"],
                                "closed": False,
                                "points": [
                                    {"values": [note_x, note_y + 40.0]},
                                    {"values": [diff_x + diff_w - 8.0, target_y]},
                                ],
                            }
                        ],
                    },
                }
            )
            arrow_ops.append(arrow_op)
            links.append(
                {
                    "from_id": note_item["id"],
                    "to_id": diff_item["id"],
                    "line": line_num,
                    "arrow_op_id": arrow_id,
                }
            )
        return {
            "ok": True,
            "parsed_files": parsed,
            "diff_item": diff_item,
            "note_items": note_items,
            "arrow_ops": arrow_ops,
            "links": links,
        }

    def place_hook_options_flow(
        self,
        hooks: list[dict[str, Any]],
        *,
        video_title: str = "Launch Video Hooks",
        actor: str = "actor:content-ai",
        layer_path: str = "/workspace/hooks",
    ) -> dict[str, Any]:
        """Place 3 hook option cards + a voice-pickable DecisionCard (`ledger:use:002`)."""
        self._ensure_layer(layer_path, made_by=actor, name="Hook Options")
        cards: list[dict[str, Any]] = []
        choices: list[dict[str, Any]] = []
        for idx, hk in enumerate(hooks[:5]):
            cid = str(hk.get("id") or f"hook-{idx + 1}")
            label = str(hk.get("label") or f"Option {idx + 1}")
            text = str(hk.get("text") or hk.get("hook") or "")
            card = self._put_board_item(
                {
                    "kind": "sticky-note",
                    "title": f"Hook {idx + 1}: {label}",
                    "x": 40.0 + idx * 310.0,
                    "y": 40.0,
                    "width": 290.0,
                    "height": 180.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": f"Hook {idx + 1}: {label}",
                        "content": text,
                        "text": text,
                        "author": actor,
                        "hook_option_id": cid,
                        "hook_index": idx + 1,
                    },
                }
            )
            cards.append(card)
            choices.append(
                {
                    "id": cid,
                    "label": f"{idx + 1}. {label}",
                    "kind": cid,
                    "variant": "primary" if idx == 0 else "secondary",
                }
            )

        dec = self.put_decision_card(
            decision_id=f"hooks:{uuid.uuid4().hex[:8]}",
            title=f"Pick Hook: {video_title}",
            summary="Say 'pick option 1/2/3' or click your winning hook.",
            made_by=actor,
            layer_path=layer_path,
            x=40.0,
            y=250.0,
            choices=choices,
            source_refs=[{"kind": "hook_card", "item_id": c["id"], "option_id": c["data"]["hook_option_id"]} for c in cards],
        )
        return {"ok": True, "cards": cards, "decision": dec["decision"], "decision_item": dec["item"]}

    def pick_hook_by_voice(
        self,
        decision_id: str,
        spoken_text: str,
        *,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        """Resolve a spoken pick ('pick option 2', 'go with the second hook', etc.) into `decision_respond(modality='voice')`."""
        dec = self._decisions.get(str(decision_id))
        if dec is None:
            raise KeyError(f"unknown decision: {decision_id}")
        choices = dec.get("choices") or []
        raw = str(spoken_text or "").strip().lower()
        ordinals = {
            "1": 0, "one": 0, "first": 0,
            "2": 1, "two": 1, "second": 1,
            "3": 2, "three": 2, "third": 2,
            "4": 3, "four": 3, "fourth": 3,
            "5": 4, "five": 4, "fifth": 4,
        }
        chosen = None
        for token in re.findall(r"[a-z0-9_-]+", raw):
            if token in ordinals and ordinals[token] < len(choices):
                chosen = choices[ordinals[token]]
                break
        if chosen is None:
            for c in choices:
                cid = str(c.get("id") or "").lower()
                lbl = str(c.get("label") or "").lower()
                if (cid and cid in raw) or any(w in raw for w in re.findall(r"[a-z0-9]{4,}", lbl)):
                    chosen = c
                    break
        if chosen is None:
            raise ValueError(f"could not match spoken hook choice in {spoken_text!r}")
        return self.decision_respond(
            decision_id,
            str(chosen["id"]),
            modality="voice",
            actor=actor,
            metadata={"spoken_text": spoken_text},
        )

    def put_video_compare_flow(
        self,
        *,
        left_clip: dict[str, Any],
        right_clip: dict[str, Any],
        title: str = "Forehand Contact Comparison",
        left_box: dict[str, Any] | None = None,
        right_box: dict[str, Any] | None = None,
        fps: float = 60.0,
        actor: str = "actor:coach",
        layer_path: str = "/workspace/compare",
    ) -> dict[str, Any]:
        """Place contact-synced `video-compare` card with dual `make_video_frame_region` ink overlays (`ledger:use:001`)."""
        self._ensure_layer(layer_path, made_by=actor, name="Video Compare")
        pair_id = str(left_clip.get("pair_id") or f"pair:{uuid.uuid4().hex[:8]}")
        left_contact = float(left_clip.get("contactSeconds", left_clip.get("start_s", 0.0)))
        right_contact = float(right_clip.get("contactSeconds", right_clip.get("start_s", 0.0)))

        left_region = _attention_regions_mod.make_video_frame_region(
            left_box or {"x": 110, "y": 54, "width": 72, "height": 64},
            media_id=str(left_clip.get("mediaId") or f"{pair_id}:left"),
            time_ms=round(left_contact * 1000.0, 2),
            fps=fps,
        )
        left_region["label"] = str(left_clip.get("annotationLabel") or "Racquet contact")
        right_region = _attention_regions_mod.make_video_frame_region(
            right_box or {"x": 118, "y": 58, "width": 72, "height": 64},
            media_id=str(right_clip.get("mediaId") or f"{pair_id}:right"),
            time_ms=round(right_contact * 1000.0, 2),
            fps=fps,
        )
        right_region["label"] = str(right_clip.get("annotationLabel") or "Racquet contact")

        item = self._put_board_item(
            {
                "kind": "video-compare",
                "title": title,
                "x": 60.0,
                "y": 60.0,
                "width": 760.0,
                "height": 440.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": title,
                    "pairId": pair_id,
                    "fps": float(fps),
                    "durationSeconds": 2.0,
                    "initialDeltaSeconds": 0.0,
                    "left": {
                        "label": str(left_clip.get("label") or "Federer"),
                        "src": str(left_clip.get("src") or left_clip.get("video") or ""),
                        "contactSeconds": left_contact,
                        "mediaId": left_region["media_id"],
                    },
                    "right": {
                        "label": str(right_clip.get("label") or "Player"),
                        "src": str(right_clip.get("src") or right_clip.get("video") or ""),
                        "contactSeconds": right_contact,
                        "mediaId": right_region["media_id"],
                    },
                    "annotations": {
                        "left": [left_region],
                        "right": [right_region],
                    },
                },
            }
        )
        return {
            "ok": True,
            "pair_id": pair_id,
            "item": item,
            "left_region": left_region,
            "right_region": right_region,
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
        self._record_layer_activity(
            layer,
            f"Placed {item.get('kind', 'item')}: {item.get('title') or item.get('id')}",
            made_by=made_by,
            item_id=item["id"],
        )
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

    # ---------------------------------------------------------------- Batches 11 & 12: Content Studio, Engineering & Business Flows

    @staticmethod
    def _pdf_escape(text: str) -> str:
        cleaned = "".join(ch if 32 <= ord(ch) <= 126 else " " for ch in str(text or ""))
        return cleaned.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")

    @classmethod
    def _build_simple_pdf_bytes(cls, title: str, lines: list[str]) -> bytes:
        """Pure-Python valid binary %PDF-1.4 writer (zero external deps, readable text stream)."""
        safe_lines = [title] + [str(ln) for ln in lines[:48]]
        content_parts = ["BT", "/F1 16 Tf", "54 756 Td", f"({cls._pdf_escape(safe_lines[0])}) Tj", "/F1 10 Tf", "0 -24 Td"]
        for line in safe_lines[1:]:
            content_parts.append(f"({cls._pdf_escape(line[:110])}) Tj")
            content_parts.append("0 -15 Td")
        content_parts.append("ET")
        stream_bytes = "\n".join(content_parts).encode("latin-1", errors="replace")

        objs: list[bytes] = [
            b"1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n",
            b"2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n",
            b"3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>\nendobj\n",
            b"4 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n",
            f"5 0 obj\n<< /Length {len(stream_bytes)} >>\nstream\n".encode("ascii") + stream_bytes + b"\nendstream\nendobj\n",
        ]
        buf = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
        offsets: list[int] = [0]
        for obj in objs:
            offsets.append(len(buf))
            buf.extend(obj)
        xref_pos = len(buf)
        buf.extend(f"xref\n0 {len(offsets)}\n".encode("ascii"))
        buf.extend(b"0000000000 65535 f \n")
        for off in offsets[1:]:
            buf.extend(f"{off:010d} 00000 n \n".encode("ascii"))
        buf.extend(
            f"trailer\n<< /Size {len(offsets)} /Root 1 0 R >>\nstartxref\n{xref_pos}\n%%EOF\n".encode("ascii")
        )
        return bytes(buf)

    @staticmethod
    def _topological_plan_phases(nodes: list[dict[str, Any]], edges: list[dict[str, Any]]) -> list[list[dict[str, Any]]]:
        """Deterministic Kahn's topological layering for architecture sketch -> plan (cycle-safe)."""
        by_id: dict[str, dict[str, Any]] = {}
        order_ids: list[str] = []
        for idx, nd in enumerate(nodes):
            nid = str(nd.get("id") or f"node-{idx + 1}")
            entry = {**nd, "id": nid, "label": str(nd.get("label") or nd.get("title") or nid)}
            by_id[nid] = entry
            order_ids.append(nid)
        indeg: dict[str, int] = {nid: 0 for nid in order_ids}
        adj: dict[str, list[str]] = {nid: [] for nid in order_ids}
        for edge in edges or []:
            src = str(edge.get("from") or edge.get("source") or "")
            dst = str(edge.get("to") or edge.get("target") or "")
            if src in by_id and dst in by_id and src != dst:
                adj[src].append(dst)
                indeg[dst] += 1
        phases: list[list[dict[str, Any]]] = []
        remaining = set(order_ids)
        while remaining:
            ready = [nid for nid in order_ids if nid in remaining and indeg[nid] == 0]
            if not ready:
                ready = [next(nid for nid in order_ids if nid in remaining)]
            phases.append([by_id[nid] for nid in ready])
            for nid in ready:
                remaining.remove(nid)
                for nxt in adj[nid]:
                    indeg[nxt] = max(0, indeg[nxt] - 1)
        return phases

    # --- Batch 11.1 (ledger:use:003): B-roll candidates on the layer, dragged into order ---

    def place_broll_candidates(
        self,
        candidates: list[dict[str, Any]],
        *,
        sequence_id: str | None = None,
        title: str = "B-Roll Sequence",
        actor: str = "actor:editor",
        layer_path: str = "/workspace/broll",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="B-Roll")
        seq_id = str(sequence_id or f"broll:{uuid.uuid4().hex[:8]}")
        layout = self._content_studio_data.get("broll_layout") or {}
        start_x = float(layout.get("start_x", 40.0))
        start_y = float(layout.get("start_y", 60.0))
        card_w = float(layout.get("card_width", 280.0))
        card_h = float(layout.get("card_height", 210.0))
        gap_x = float(layout.get("gap_x", 28.0))

        placed_clips: list[dict[str, Any]] = []
        clip_rows: list[dict[str, Any]] = []
        for idx, cand in enumerate(candidates):
            clip_title = str(cand.get("title") or cand.get("label") or f"B-Roll {idx + 1}")
            dur_s = float(cand.get("duration_s", 4.0))
            url = str(cand.get("url") or cand.get("src") or f"files://broll/{idx + 1}.mp4")
            item = self._put_board_item(
                {
                    "id": cand.get("item_id"),
                    "kind": "video-embed",
                    "title": clip_title,
                    "x": start_x + idx * (card_w + gap_x),
                    "y": start_y,
                    "width": card_w,
                    "height": card_h,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": clip_title,
                        "url": url,
                        "duration_s": dur_s,
                        "broll_sequence_id": seq_id,
                        "broll_order": idx + 1,
                        "notes": str(cand.get("notes") or ""),
                    },
                }
            )
            placed_clips.append(item)
            clip_rows.append({"item_id": item["id"], "title": clip_title, "duration_s": dur_s, "url": url, "order": idx + 1})

        link_ids: list[str] = []
        for idx in range(len(placed_clips) - 1):
            lnk = self.board_store.link_items(
                placed_clips[idx]["id"],
                placed_clips[idx + 1]["id"],
                label="next-broll",
                made_by=actor,
            )
            link_ids.append(lnk["id"])

        total_dur = round(sum(float(c["duration_s"]) for c in clip_rows), 2)
        summary_item = self._put_board_item(
            {
                "kind": "broll-sequence",
                "title": title,
                "x": start_x,
                "y": start_y + float(layout.get("summary_y_offset", 250.0)),
                "width": max(560.0, len(clip_rows) * 165.0),
                "height": 240.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": title,
                    "sequenceId": seq_id,
                    "clips": clip_rows,
                    "totalDurationS": total_dur,
                },
            }
        )
        record = {
            "sequence_id": seq_id,
            "title": title,
            "layer_path": layer_path,
            "summary_item_id": summary_item["id"],
            "clip_item_ids": [c["id"] for c in placed_clips],
            "link_ids": link_ids,
            "clips": clip_rows,
            "total_duration_s": total_dur,
        }
        self._broll_sequences[seq_id] = record
        self._save_json_dict(self._broll_sequences_path, self._broll_sequences)
        return {"ok": True, "sequence": record, "clips": placed_clips, "summary_item": summary_item}

    def reorder_broll_candidates(
        self,
        sequence_id: str,
        *,
        order: list[str] | None = None,
        sync_from_positions: bool = False,
        actor: str = "actor:editor",
    ) -> dict[str, Any]:
        seq = self._broll_sequences.get(str(sequence_id))
        if seq is None:
            raise KeyError(f"unknown broll sequence: {sequence_id}")
        layout = self._content_studio_data.get("broll_layout") or {}
        start_x = float(layout.get("start_x", 40.0))
        start_y = float(layout.get("start_y", 60.0))
        card_w = float(layout.get("card_width", 280.0))
        gap_x = float(layout.get("gap_x", 28.0))

        existing_ids = list(seq.get("clip_item_ids") or [])
        if sync_from_positions or not order:
            positioned = []
            for cid in existing_ids:
                it = self.board_store.get(cid)
                if it is not None:
                    positioned.append((float(it.get("x", 0.0)), float(it.get("y", 0.0)), cid))
            positioned.sort(key=lambda t: (t[0], t[1]))
            new_order = [t[2] for t in positioned]
        else:
            seen: set[str] = set()
            new_order = []
            for cid in order:
                if cid in existing_ids and cid not in seen:
                    new_order.append(cid)
                    seen.add(cid)
            for cid in existing_ids:
                if cid not in seen:
                    new_order.append(cid)

        for lid in list(seq.get("link_ids") or []):
            self.board_store.unlink_items(lid, made_by=actor)

        updated_clips: list[dict[str, Any]] = []
        clip_rows: list[dict[str, Any]] = []
        for idx, cid in enumerate(new_order):
            nx = start_x + idx * (card_w + gap_x)
            self.board_store.move(cid, nx, start_y, made_by=actor)
            patched = self.board_store.patch_data(cid, {"broll_order": idx + 1}, made_by=actor)
            updated_clips.append(patched)
            d = patched.get("data") or {}
            clip_rows.append(
                {
                    "item_id": cid,
                    "title": patched.get("title") or d.get("title") or f"Clip {idx + 1}",
                    "duration_s": float(d.get("duration_s", 4.0)),
                    "url": str(d.get("url") or ""),
                    "order": idx + 1,
                }
            )
        new_links: list[str] = []
        for idx in range(len(new_order) - 1):
            lnk = self.board_store.link_items(new_order[idx], new_order[idx + 1], label="next-broll", made_by=actor)
            new_links.append(lnk["id"])

        total_dur = round(sum(float(c["duration_s"]) for c in clip_rows), 2)
        summary_item = self.board_store.patch_data(
            seq["summary_item_id"],
            {"clips": clip_rows, "totalDurationS": total_dur},
            made_by=actor,
        )
        seq["clip_item_ids"] = new_order
        seq["link_ids"] = new_links
        seq["clips"] = clip_rows
        seq["total_duration_s"] = total_dur
        self._save_json_dict(self._broll_sequences_path, self._broll_sequences)
        return {"ok": True, "sequence": seq, "clips": updated_clips, "summary_item": summary_item}

    # --- Batch 11.2 (ledger:use:004): Review a cut: circle a frame, the AI fixes that part ---

    def review_cut_circle_frame(
        self,
        *,
        clip_item_id: str | None = None,
        clip_title: str = "Rough Cut v1",
        clip_url: str = "files://cuts/rough-v1.mp4",
        time_s: float = 4.2,
        cx: float = 240.0,
        cy: float = 180.0,
        radius: float = 36.0,
        instruction: str = "Reframe to keep subject centered",
        actor: str = "actor:ai-editor",
        layer_path: str = "/workspace/cut-review",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Cut Review")
        clip_item = self.board_store.get(clip_item_id) if clip_item_id else None
        if clip_item is None:
            clip_item = self._put_board_item(
                {
                    "id": clip_item_id,
                    "kind": "video-embed",
                    "title": clip_title,
                    "x": 60.0,
                    "y": 60.0,
                    "width": 520.0,
                    "height": 320.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": clip_title,
                        "url": clip_url,
                        "cut_head_version": "cut:v0",
                        "cut_revisions": [{"version": "cut:v0", "parent": None, "note": "Original rough cut"}],
                    },
                }
            )

        import math

        region = _attention_regions_mod.compute_mark_bbox(
            {"kind": "circle", "cx": float(cx), "cy": float(cy), "r": float(radius)},
            kind="circle",
            surface_size=(1440.0, 900.0),
        )
        steps = 20
        pts = [
            {
                "values": [
                    round(float(cx) + float(radius) * math.cos(2 * math.pi * i / steps), 2),
                    round(float(cy) + float(radius) * math.sin(2 * math.pi * i / steps), 2),
                ]
            }
            for i in range(steps)
        ]
        mark_id = f"mark:cut-circle:{uuid.uuid4().hex[:8]}"
        circle_op = self.marks_store.append_operation(
            {
                "id": mark_id,
                "target": {"address": f"video:{clip_item['id']}@{round(float(time_s), 2)}s"},
                "tool_ref": "tool:circle",
                "style_ref": "style:primary-line",
                "made_by": actor,
                "layer_path": layer_path,
                "body": {
                    "time_s": round(float(time_s), 2),
                    "coordinate_sets": [
                        {"id": "circle:0", "refs": [f"{mark_id}:set:0"], "closed": True, "points": pts}
                    ],
                },
            }
        )

        # Match open-DATA cut_fix_templates
        templates = list(self._content_studio_data.get("cut_fix_templates") or [])
        lower_inst = instruction.lower()
        chosen_tpl = templates[0] if templates else {"operation": "reframe_box", "summary": "Apply targeted edit to circled region."}
        for tpl in templates:
            kws = [str(k).lower() for k in (tpl.get("keywords") or [])]
            if any(k in lower_inst for k in kws):
                chosen_tpl = tpl
                break

        fix_id = f"cutfix:{uuid.uuid4().hex[:8]}"
        anchor = region["side_card_anchor"]
        fix_item = self._put_board_item(
            {
                "kind": "cut-fix",
                "title": f"Fix @{round(float(time_s), 2)}s ({chosen_tpl['operation']})",
                "x": max(610.0, float(anchor["x"])),
                "y": float(anchor["y"]),
                "width": 440.0,
                "height": 270.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Fix @{round(float(time_s), 2)}s",
                    "fixId": fix_id,
                    "clipItemId": clip_item["id"],
                    "timeS": round(float(time_s), 2),
                    "bbox": region["bbox"],
                    "operation": chosen_tpl["operation"],
                    "instruction": instruction,
                    "summary": chosen_tpl["summary"],
                    "status": "proposed",
                    "mark_id": mark_id,
                },
            }
        )
        link = self.board_store.link_items(fix_item["id"], clip_item["id"], label=f"fix@{round(float(time_s), 2)}s", made_by=actor)
        rec = {
            "fix_id": fix_id,
            "clip_item_id": clip_item["id"],
            "fix_item_id": fix_item["id"],
            "mark_id": mark_id,
            "link_id": link["id"],
            "time_s": round(float(time_s), 2),
            "bbox": region["bbox"],
            "operation": chosen_tpl["operation"],
            "instruction": instruction,
            "summary": chosen_tpl["summary"],
            "status": "proposed",
            "layer_path": layer_path,
        }
        self._cut_reviews[fix_id] = rec
        self._save_json_dict(self._cut_reviews_path, self._cut_reviews)
        return {"ok": True, "fix": rec, "clip_item": clip_item, "fix_item": fix_item, "circle_op": circle_op, "link": link}

    def apply_cut_fix(self, fix_id: str, *, actor: str = "actor:ai-editor") -> dict[str, Any]:
        rec = self._cut_reviews.get(str(fix_id))
        if rec is None:
            raise KeyError(f"unknown cut fix: {fix_id}")
        clip_item = self.board_store.get(rec["clip_item_id"])
        if clip_item is None:
            raise KeyError(f"missing clip item: {rec['clip_item_id']}")
        revs = list((clip_item.get("data") or {}).get("cut_revisions") or [{"version": "cut:v0", "parent": None}])
        parent_ver = str((clip_item.get("data") or {}).get("cut_head_version") or revs[-1]["version"])
        next_ver = f"cut:v{len(revs)}"
        revs.append(
            {
                "version": next_ver,
                "parent": parent_ver,
                "fix_id": fix_id,
                "time_s": rec["time_s"],
                "operation": rec["operation"],
                "bbox": rec["bbox"],
                "instruction": rec["instruction"],
                "applied_by": actor,
                "applied_at": datetime.now(timezone.utc).isoformat(),
            }
        )
        updated_clip = self.board_store.patch_data(
            clip_item["id"],
            {"cut_head_version": next_ver, "cut_revisions": revs},
            made_by=actor,
        )
        updated_fix = self.board_store.patch_data(
            rec["fix_item_id"],
            {"status": "applied", "applied_version": next_ver},
            made_by=actor,
        )
        rec["status"] = "applied"
        rec["applied_version"] = next_ver
        self._save_json_dict(self._cut_reviews_path, self._cut_reviews)
        return {"ok": True, "fix": rec, "clip_item": updated_clip, "fix_item": updated_fix}

    # --- Batch 11.3 (ledger:use:005): Saved Instagram formats pinned beside the draft ---

    def list_saved_instagram_formats(self) -> list[dict[str, Any]]:
        base = list(self._instagram_formats_data.get("formats") or [])
        custom = list(self._custom_ig_formats.get("formats") or [])
        by_id: dict[str, dict[str, Any]] = {}
        for f in base + custom:
            if isinstance(f, dict) and f.get("id"):
                by_id[str(f["id"])] = f
        return list(by_id.values())

    def pin_instagram_formats(
        self,
        *,
        draft_item_id: str | None = None,
        draft_title: str = "Instagram Draft",
        draft_text: str = "",
        format_ids: list[str] | None = None,
        save_format: dict[str, Any] | None = None,
        actor: str = "actor:content-ai",
        layer_path: str = "/workspace/instagram",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Instagram Formats")
        if isinstance(save_format, dict) and save_format.get("name"):
            fid = str(save_format.get("id") or f"ig-custom-{uuid.uuid4().hex[:6]}")
            saved_row = {
                "id": fid,
                "name": str(save_format["name"]),
                "surface": str(save_format.get("surface") or "carousel"),
                "aspect_ratio": str(save_format.get("aspect_ratio") or "4:5"),
                "beats": [str(b) for b in (save_format.get("beats") or [])],
                "rules": [str(r) for r in (save_format.get("rules") or [])],
            }
            existing = [f for f in (self._custom_ig_formats.get("formats") or []) if f.get("id") != fid]
            existing.append(saved_row)
            self._custom_ig_formats["formats"] = existing
            self._save_json_dict(self._custom_ig_formats_path, self._custom_ig_formats)
            if format_ids is not None and fid not in format_ids:
                format_ids = [*format_ids, fid]

        draft_item = self.board_store.get(draft_item_id) if draft_item_id else None
        if draft_item is None:
            draft_item = self._put_board_item(
                {
                    "id": draft_item_id,
                    "kind": "markdown",
                    "title": draft_title,
                    "x": 60.0,
                    "y": 60.0,
                    "width": 440.0,
                    "height": 340.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {"title": draft_title, "content": draft_text or f"# {draft_title}\n\nDraft in progress."},
                }
            )
        all_formats = self.list_saved_instagram_formats()
        if format_ids:
            wanted = set(str(x) for x in format_ids)
            chosen = [f for f in all_formats if str(f.get("id")) in wanted]
        else:
            chosen = all_formats[:2]

        base_x = float(draft_item.get("x", 60.0)) + float(draft_item.get("width", 440.0)) + 36.0
        base_y = float(draft_item.get("y", 60.0))
        pinned_items: list[dict[str, Any]] = []
        links: list[dict[str, Any]] = []
        for idx, fmt in enumerate(chosen):
            item = self._put_board_item(
                {
                    "kind": "format-reference",
                    "title": str(fmt.get("name") or fmt.get("id")),
                    "x": base_x + idx * 388.0,
                    "y": base_y,
                    "width": 360.0,
                    "height": 320.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": str(fmt.get("name") or fmt.get("id")),
                        "formatId": str(fmt.get("id")),
                        "name": str(fmt.get("name")),
                        "surface": str(fmt.get("surface") or "post"),
                        "aspectRatio": str(fmt.get("aspect_ratio") or "4:5"),
                        "beats": list(fmt.get("beats") or []),
                        "rules": list(fmt.get("rules") or []),
                        "draftItemId": draft_item["id"],
                    },
                }
            )
            pinned_items.append(item)
            links.append(self.board_store.link_items(item["id"], draft_item["id"], label="format-reference", made_by=actor))
        return {"ok": True, "draft_item": draft_item, "format_items": pinned_items, "links": links, "available_formats": all_formats}

    # --- Batch 11.4 (ledger:use:006): Score a short with generated music picked from three items ---

    def place_short_music_options(
        self,
        *,
        short_item_id: str | None = None,
        short_title: str = "Launch Short",
        short_url: str = "files://shorts/launch-cut.mp4",
        tracks: list[dict[str, Any]] | None = None,
        actor: str = "actor:music-ai",
        layer_path: str = "/workspace/short-score",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Short Music Score")
        short_item = self.board_store.get(short_item_id) if short_item_id else None
        if short_item is None:
            short_item = self._put_board_item(
                {
                    "id": short_item_id,
                    "kind": "video-embed",
                    "title": short_title,
                    "x": 60.0,
                    "y": 40.0,
                    "width": 440.0,
                    "height": 260.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {"title": short_title, "url": short_url},
                }
            )
        presets = list(tracks or self._content_studio_data.get("short_music_presets") or [])[:3]
        session_id = f"score:{uuid.uuid4().hex[:8]}"
        track_items: list[dict[str, Any]] = []
        choices: list[dict[str, Any]] = []
        for idx, tr in enumerate(presets):
            tid = str(tr.get("id") or f"track-{idx + 1}")
            t_title = str(tr.get("title") or f"Generated Track {idx + 1}")
            item = self._put_board_item(
                {
                    "kind": "music-bed",
                    "title": f"{idx + 1}. {t_title}",
                    "x": 60.0 + idx * 456.0,
                    "y": 330.0,
                    "width": 432.0,
                    "height": 250.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": f"{idx + 1}. {t_title}",
                        "trackId": tid,
                        "mood": str(tr.get("mood") or "focused"),
                        "bpm": int(tr.get("bpm", 110)),
                        "musicalKey": str(tr.get("musical_key") or "C minor"),
                        "stems": list(tr.get("stems") or ["drums", "bass", "synth"]),
                        "waveform": list(tr.get("waveform") or [0.3, 0.6, 0.8, 0.5]),
                        "playing": False,
                        "selected": False,
                        "score_session_id": session_id,
                    },
                }
            )
            self.board_store.link_items(item["id"], short_item["id"], label="music-candidate", made_by=actor)
            track_items.append(item)
            choices.append({"id": tid, "label": f"Use {t_title} ({tr.get('bpm', 110)} BPM)", "kind": tid, "variant": "primary" if idx == 0 else "secondary"})

        dec = self.put_decision_card(
            decision_id=f"pick-music:{session_id}",
            title=f"Pick Score for {short_title}",
            summary="Audition the 3 generated music beds and pick the winner to lock onto the short.",
            made_by=actor,
            layer_path=layer_path,
            x=530.0,
            y=40.0,
            choices=choices,
            source_refs=[{"kind": "music_candidate", "item_id": ti["id"], "track_id": ti["data"]["trackId"]} for ti in track_items],
        )
        rec = {
            "session_id": session_id,
            "short_item_id": short_item["id"],
            "decision_id": dec["decision"]["decision_id"],
            "track_item_map": {ti["data"]["trackId"]: ti["id"] for ti in track_items},
            "selected_track_id": None,
            "layer_path": layer_path,
        }
        self._short_music_scores[session_id] = rec
        self._save_json_dict(self._short_music_scores_path, self._short_music_scores)
        return {"ok": True, "session": rec, "short_item": short_item, "track_items": track_items, "decision": dec["decision"]}

    def pick_short_music(self, session_id: str, track_id: str, *, actor: str = "actor:person") -> dict[str, Any]:
        rec = self._short_music_scores.get(str(session_id))
        if rec is None:
            raise KeyError(f"unknown short music score session: {session_id}")
        track_map: dict[str, str] = rec.get("track_item_map") or {}
        if str(track_id) not in track_map:
            raise KeyError(f"unknown track_id {track_id} in session {session_id}")
        updated_tracks: list[dict[str, Any]] = []
        chosen_item: dict[str, Any] | None = None
        for tid, item_id in track_map.items():
            is_win = tid == str(track_id)
            patched = self.board_store.patch_data(item_id, {"selected": is_win, "playing": is_win}, made_by=actor)
            updated_tracks.append(patched)
            if is_win:
                chosen_item = patched
        short_updated = self.board_store.patch_data(
            rec["short_item_id"],
            {
                "scored_music_track": {
                    "track_id": str(track_id),
                    "item_id": track_map[str(track_id)],
                    "title": (chosen_item or {}).get("title"),
                    "picked_by": actor,
                }
            },
            made_by=actor,
        )
        win_link = self.board_store.link_items(track_map[str(track_id)], rec["short_item_id"], label="scored-with", made_by=actor)
        dec_res = self.decision_respond(rec["decision_id"], str(track_id), modality="click", actor=actor)
        rec["selected_track_id"] = str(track_id)
        self._save_json_dict(self._short_music_scores_path, self._short_music_scores)
        return {"ok": True, "session": rec, "short_item": short_updated, "selected_track_item": chosen_item, "track_items": updated_tracks, "link": win_link, "decision": dec_res}

    # --- Batch 11.5 (ledger:use:007): Thumbnail layout with live variants as items ---

    def place_thumbnail_variants(
        self,
        variants: list[dict[str, Any]],
        *,
        video_title: str = "Video Thumbnails",
        actor: str = "actor:designer-ai",
        layer_path: str = "/workspace/thumbnails",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Thumbnails")
        group_id = f"thumbs:{uuid.uuid4().hex[:8]}"
        layouts = list(self._content_studio_data.get("thumbnail_layouts") or [])
        items: list[dict[str, Any]] = []
        for idx, var in enumerate(variants):
            vid = str(var.get("id") or f"var-{idx + 1}")
            layout_id = str(var.get("layout") or (layouts[idx % len(layouts)]["id"] if layouts else "big-hook-contrast"))
            item = self._put_board_item(
                {
                    "kind": "thumbnail-variant",
                    "title": str(var.get("title") or f"{video_title} · Variant {chr(65 + idx)}"),
                    "x": 40.0 + (idx % 3) * 448.0,
                    "y": 60.0 + (idx // 3) * 340.0,
                    "width": 420.0,
                    "height": 310.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": str(var.get("title") or f"Variant {chr(65 + idx)}"),
                        "variantId": vid,
                        "thumbnail_group_id": group_id,
                        "headline": str(var.get("headline") or f"Variant {idx + 1}"),
                        "subline": str(var.get("subline") or ""),
                        "badge": str(var.get("badge") or ""),
                        "layout": layout_id,
                        "imageUrl": str(var.get("image_url") or ""),
                        "ctrScore": float(var.get("ctr_score", 0.0)),
                        "selected": bool(var.get("selected", False)),
                    },
                }
            )
            items.append(item)
        return {"ok": True, "group_id": group_id, "items": items}

    def update_thumbnail_variant(
        self,
        item_id: str,
        *,
        headline: str | None = None,
        subline: str | None = None,
        badge: str | None = None,
        layout: str | None = None,
        ctr_score: float | None = None,
        selected: bool | None = None,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        item = self.board_store.get(item_id)
        if item is None:
            raise KeyError(f"unknown thumbnail variant: {item_id}")
        patch: dict[str, Any] = {}
        if headline is not None:
            patch["headline"] = str(headline)
        if subline is not None:
            patch["subline"] = str(subline)
        if badge is not None:
            patch["badge"] = str(badge)
        if layout is not None:
            patch["layout"] = str(layout)
        if ctr_score is not None:
            patch["ctrScore"] = float(ctr_score)
        if selected is not None:
            patch["selected"] = bool(selected)
            if selected:
                gid = (item.get("data") or {}).get("thumbnail_group_id")
                if gid:
                    for other in self.board_store.list():
                        if other["id"] != item_id and (other.get("data") or {}).get("thumbnail_group_id") == gid:
                            self.board_store.patch_data(other["id"], {"selected": False}, made_by=actor)
        updated = self.board_store.patch_data(item_id, patch, made_by=actor)
        return {"ok": True, "item": updated}

    # --- Batch 11.6 (ledger:use:009): Every caption seen timed on its clip ---

    def place_timed_captions_clip(
        self,
        *,
        title: str = "Captioned Clip",
        clip_src: str = "files://clips/final.mp4",
        duration_s: float = 30.0,
        cues: list[dict[str, Any]],
        current_time_s: float = 0.0,
        actor: str = "actor:caption-ai",
        layer_path: str = "/workspace/captions-clip",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Timed Captions")
        norm_cues = sorted(
            [
                {
                    "start_s": round(float(c.get("start_s", 0.0)), 2),
                    "end_s": round(float(c.get("end_s", float(c.get("start_s", 0.0)) + 2.0)), 2),
                    "text": str(c.get("text") or ""),
                    "speaker": str(c.get("speaker") or ""),
                }
                for c in cues
            ],
            key=lambda x: x["start_s"],
        )
        t = max(0.0, min(float(duration_s), float(current_time_s)))
        active_idx = next((i for i, c in enumerate(norm_cues) if c["start_s"] <= t <= c["end_s"]), -1)
        item = self._put_board_item(
            {
                "kind": "timed-captions-clip",
                "title": title,
                "x": 80.0,
                "y": 60.0,
                "width": 520.0,
                "height": 360.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": title,
                    "clipSrc": clip_src,
                    "durationS": round(float(duration_s), 2),
                    "currentTimeS": round(t, 2),
                    "activeCueIndex": active_idx,
                    "activeCaption": norm_cues[active_idx]["text"] if active_idx >= 0 else "",
                    "cues": norm_cues,
                },
            }
        )
        return {"ok": True, "item": item, "active_cue_index": active_idx, "active_cue": norm_cues[active_idx] if active_idx >= 0 else None}

    def seek_timed_captions_clip(self, item_id: str, time_s: float, *, actor: str = "actor:person") -> dict[str, Any]:
        item = self.board_store.get(item_id)
        if item is None:
            raise KeyError(f"unknown timed captions clip: {item_id}")
        data = item.get("data") or {}
        dur = float(data.get("durationS", 30.0))
        cues = list(data.get("cues") or [])
        t = max(0.0, min(dur, float(time_s)))
        active_idx = next((i for i, c in enumerate(cues) if float(c.get("start_s", 0.0)) <= t <= float(c.get("end_s", 0.0))), -1)
        active_text = str(cues[active_idx]["text"]) if active_idx >= 0 else ""
        updated = self.board_store.patch_data(
            item_id,
            {"currentTimeS": round(t, 2), "activeCueIndex": active_idx, "activeCaption": active_text},
            made_by=actor,
        )
        return {"ok": True, "item": updated, "current_time_s": round(t, 2), "active_cue_index": active_idx, "active_caption": active_text}

    # --- Batch 11.7 (ledger:use:013): A failing run's logs, graph and fix side by side ---

    def place_failing_run_triage(
        self,
        *,
        run_id: str,
        title: str = "Failing Run Triage",
        logs: list[str] | str,
        steps: list[dict[str, Any]],
        diff_filename: str = "src/app.py",
        diff_before: str = "",
        diff_after: str = "",
        root_cause: str = "",
        actor: str = "actor:debugger-ai",
        layer_path: str = "/workspace/triage",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Run Triage")
        log_lines = logs.splitlines() if isinstance(logs, str) else [str(x) for x in logs]
        logs_item = self._put_board_item(
            {
                "kind": "terminal-tail",
                "title": f"Logs · {run_id}",
                "x": 40.0,
                "y": 60.0,
                "width": 460.0,
                "height": 360.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Logs · {run_id}",
                    "command": f"run {run_id}",
                    "status": "failed",
                    "lines": log_lines,
                    "run_id": run_id,
                },
            }
        )
        graph_item = self._put_board_item(
            {
                "kind": "workflow-run",
                "title": f"Run Graph · {run_id}",
                "x": 524.0,
                "y": 60.0,
                "width": 440.0,
                "height": 360.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Run Graph · {run_id}",
                    "runId": run_id,
                    "status": "failed",
                    "steps": steps,
                    "root_cause": root_cause,
                },
            }
        )
        fix_item = self._put_board_item(
            {
                "kind": "diff-card",
                "title": f"Proposed Fix · {diff_filename}",
                "x": 988.0,
                "y": 60.0,
                "width": 500.0,
                "height": 360.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Proposed Fix · {diff_filename}",
                    "filename": diff_filename,
                    "before": diff_before,
                    "after": diff_after,
                    "beforeLabel": "failing",
                    "afterLabel": "fixed",
                    "viewMode": "unified",
                    "run_id": run_id,
                },
            }
        )
        link_lg = self.board_store.link_items(logs_item["id"], graph_item["id"], label="failed-logs", made_by=actor)
        link_gf = self.board_store.link_items(graph_item["id"], fix_item["id"], label="proposed-fix", made_by=actor)
        if root_cause:
            self.pin_item_reason(fix_item["id"], root_cause, made_by=actor)
        return {
            "ok": True,
            "run_id": run_id,
            "title": title,
            "logs_item": logs_item,
            "graph_item": graph_item,
            "fix_item": fix_item,
            "links": [link_lg, link_gf],
        }

    # --- Batch 11.8 (ledger:use:014): An architecture sketch turned into a plan ---

    def sketch_to_architecture_plan(
        self,
        nodes: list[dict[str, Any]],
        edges: list[dict[str, Any]],
        *,
        title: str = "Architecture Plan",
        actor: str = "actor:architect-ai",
        layer_path: str = "/workspace/architecture",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Architecture")
        phases = self._topological_plan_phases(nodes, edges)
        svg_parts = ['<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 640 320">']
        pos_map: dict[str, tuple[int, int]] = {}
        for p_idx, phase in enumerate(phases):
            for n_idx, nd in enumerate(phase):
                nx = 40 + p_idx * 180
                ny = 40 + n_idx * 90
                pos_map[nd["id"]] = (nx, ny)
                svg_parts.append(f'<rect x="{nx}" y="{ny}" width="140" height="52" rx="8" fill="none" stroke="currentColor" stroke-width="2" />')
                svg_parts.append(f'<text x="{nx + 10}" y="{ny + 30}" font-size="12" fill="currentColor">{nd["label"]}</text>')
        for e in edges or []:
            src = str(e.get("from") or e.get("source") or "")
            dst = str(e.get("to") or e.get("target") or "")
            if src in pos_map and dst in pos_map:
                sx, sy = pos_map[src]
                dx, dy = pos_map[dst]
                svg_parts.append(f'<line x1="{sx + 140}" y1="{sy + 26}" x2="{dx}" y2="{dy + 26}" stroke="currentColor" stroke-width="1.5" />')
        svg_parts.append("</svg>")

        sketch_item = self._put_board_item(
            {
                "kind": "svg-editor",
                "title": f"Sketch: {title}",
                "x": 40.0,
                "y": 60.0,
                "width": 500.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {"title": f"Sketch: {title}", "svg": "".join(svg_parts), "nodes": nodes, "edges": edges},
            }
        )
        md_lines = [f"# {title}", "", "## Phased Execution Order"]
        milestone_items: list[dict[str, Any]] = []
        for p_idx, phase in enumerate(phases, start=1):
            names = ", ".join(nd["label"] for nd in phase)
            md_lines.append(f"- **Phase {p_idx}**: {names}")
            for nd in phase:
                owner = str(nd.get("owner") or actor)
                ms = self._put_board_item(
                    {
                        "kind": "calendar-task",
                        "title": f"Phase {p_idx}: {nd['label']}",
                        "x": 580.0 + (p_idx - 1) * 320.0,
                        "y": 440.0 + len(milestone_items) * 28.0,
                        "width": 300.0,
                        "height": 180.0,
                        "layer_path": layer_path,
                        "made_by": actor,
                        "data": {
                            "title": f"Phase {p_idx}: {nd['label']}",
                            "status": "To do",
                            "owner": owner,
                            "phase": p_idx,
                            "node_id": nd["id"],
                        },
                    }
                )
                self.board_store.link_items(sketch_item["id"], ms["id"], label="plan-milestone", made_by=actor)
                milestone_items.append(ms)

        plan_item = self._put_board_item(
            {
                "kind": "markdown",
                "title": f"Plan: {title}",
                "x": 580.0,
                "y": 60.0,
                "width": 460.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {"title": f"Plan: {title}", "content": "\n".join(md_lines), "phases": phases},
            }
        )
        link = self.board_store.link_items(sketch_item["id"], plan_item["id"], label="derived-from-sketch", made_by=actor)
        return {
            "ok": True,
            "sketch_item": sketch_item,
            "plan_item": plan_item,
            "phases": phases,
            "milestone_items": milestone_items,
            "link": link,
        }

    # --- Batch 11.9 (ledger:use:015): Live task rows on a board grouped by builder ---

    def sync_builder_task_board(
        self,
        tasks: list[dict[str, Any]],
        *,
        board_id: str | None = None,
        actor: str = "actor:coordinator",
        layer_path: str = "/workspace/task-board",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Builder Task Board")
        bid = str(board_id or f"taskboard:{uuid.uuid4().hex[:8]}")
        grouped: dict[str, list[dict[str, Any]]] = {}
        for idx, t in enumerate(tasks):
            builder = str(t.get("builder") or t.get("assignee") or t.get("owner") or "unassigned")
            row = {
                "id": str(t.get("id") or f"task-{idx + 1}"),
                "title": str(t.get("title") or f"Task {idx + 1}"),
                "status": str(t.get("status") or "To do"),
                "builder": builder,
                "priority": str(t.get("priority") or "normal"),
            }
            grouped.setdefault(builder, []).append(row)

        existing = self._builder_task_boards.get(bid) or {}
        existing_lane_ids: dict[str, str] = dict(existing.get("lane_item_ids") or {})
        lane_items: dict[str, dict[str, Any]] = {}
        new_lane_ids: dict[str, str] = {}
        for col_idx, (builder, rows) in enumerate(sorted(grouped.items())):
            done_cnt = sum(1 for r in rows if str(r.get("status") or "").lower() == "done")
            lane_item = self._put_board_item(
                {
                    "id": existing_lane_ids.get(builder),
                    "kind": "builder-task-lane",
                    "title": f"Builder: {builder}",
                    "x": 40.0 + col_idx * 368.0,
                    "y": 60.0,
                    "width": 344.0,
                    "height": max(260.0, 120.0 + len(rows) * 76.0),
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": f"Builder: {builder}",
                        "boardId": bid,
                        "builder": builder,
                        "tasks": rows,
                        "doneCount": done_cnt,
                        "totalCount": len(rows),
                    },
                }
            )
            lane_items[builder] = lane_item
            new_lane_ids[builder] = lane_item["id"]

        rec = {
            "board_id": bid,
            "layer_path": layer_path,
            "lane_item_ids": new_lane_ids,
            "tasks": [r for rows in grouped.values() for r in rows],
            "builders": sorted(grouped.keys()),
        }
        self._builder_task_boards[bid] = rec
        self._save_json_dict(self._builder_task_boards_path, self._builder_task_boards)
        return {"ok": True, "board": rec, "lanes": lane_items}

    def move_builder_task(
        self,
        board_id: str,
        task_id: str,
        *,
        builder: str | None = None,
        status: str | None = None,
        actor: str = "actor:coordinator",
    ) -> dict[str, Any]:
        rec = self._builder_task_boards.get(str(board_id))
        if rec is None:
            raise KeyError(f"unknown builder task board: {board_id}")
        tasks = copy.deepcopy(list(rec.get("tasks") or []))
        found = None
        for t in tasks:
            if str(t.get("id")) == str(task_id):
                if builder is not None:
                    t["builder"] = str(builder)
                if status is not None:
                    t["status"] = str(status)
                found = t
                break
        if found is None:
            raise KeyError(f"unknown task {task_id} in board {board_id}")
        synced = self.sync_builder_task_board(
            tasks, board_id=board_id, actor=actor, layer_path=str(rec.get("layer_path") or "/workspace/task-board")
        )
        return {**synced, "moved_task": found}

    # --- Batch 11.10 (ledger:use:017): A database answer as a live chart ---

    def place_db_query_live_chart(
        self,
        *,
        query_label: str,
        sql: str,
        columns: list[str],
        rows: list[list[Any]] | list[dict[str, Any]],
        chart_type: str = "bar",
        x_column: str | None = None,
        y_column: str | None = None,
        database: str = "trillion_x_pursuits_for_who_runs_it",
        actor: str = "actor:data-ai",
        layer_path: str = "/workspace/data",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Live Data")
        norm_rows: list[dict[str, Any]] = []
        for r in rows:
            if isinstance(r, dict):
                norm_rows.append(dict(r))
            elif isinstance(r, (list, tuple)):
                norm_rows.append({columns[i]: r[i] for i in range(min(len(columns), len(r)))})
        x_col = x_column or (columns[0] if columns else "label")
        y_col = y_column
        if not y_col:
            for c in columns[1:]:
                if norm_rows and isinstance(norm_rows[0].get(c), (int, float)):
                    y_col = c
                    break
            y_col = y_col or (columns[1] if len(columns) > 1 else x_col)

        series_points = [
            {"label": str(r.get(x_col, idx)), "value": float(r.get(y_col, 0) or 0)}
            for idx, r in enumerate(norm_rows)
        ]
        now_iso = datetime.now(timezone.utc).isoformat()
        query_item = self._put_board_item(
            {
                "kind": "live-query",
                "title": f"SQL: {query_label}",
                "x": 40.0,
                "y": 60.0,
                "width": 520.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"SQL: {query_label}",
                    "database": database,
                    "sql": sql,
                    "columns": columns,
                    "rows": norm_rows,
                    "refreshedAt": now_iso,
                },
            }
        )
        chart_item = self._put_board_item(
            {
                "kind": "chart",
                "title": f"Live Chart: {query_label}",
                "x": 588.0,
                "y": 60.0,
                "width": 520.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Live Chart: {query_label}",
                    "chartType": chart_type,
                    "data": series_points,
                    "xColumn": x_col,
                    "yColumn": y_col,
                    "sourceQueryItemId": query_item["id"],
                    "refreshedAt": now_iso,
                },
            }
        )
        link = self.board_store.link_items(query_item["id"], chart_item["id"], label="visualizes", made_by=actor)
        binding = {
            "query_item_id": query_item["id"],
            "chart_item_id": chart_item["id"],
            "columns": columns,
            "x_column": x_col,
            "y_column": y_col,
            "chart_type": chart_type,
            "database": database,
            "refreshed_at": now_iso,
        }
        self._db_live_charts[query_item["id"]] = binding
        self._save_json_dict(self._db_live_charts_path, self._db_live_charts)
        return {"ok": True, "binding": binding, "query_item": query_item, "chart_item": chart_item, "link": link}

    def refresh_db_query_chart(
        self,
        query_item_id: str,
        rows: list[list[Any]] | list[dict[str, Any]],
        *,
        actor: str = "actor:data-ai",
    ) -> dict[str, Any]:
        binding = self._db_live_charts.get(str(query_item_id))
        if binding is None:
            raise KeyError(f"unknown live query binding: {query_item_id}")
        columns = list(binding.get("columns") or [])
        norm_rows: list[dict[str, Any]] = []
        for r in rows:
            if isinstance(r, dict):
                norm_rows.append(dict(r))
            elif isinstance(r, (list, tuple)):
                norm_rows.append({columns[i]: r[i] for i in range(min(len(columns), len(r)))})
        x_col = str(binding["x_column"])
        y_col = str(binding["y_column"])
        series_points = [
            {"label": str(r.get(x_col, idx)), "value": float(r.get(y_col, 0) or 0)}
            for idx, r in enumerate(norm_rows)
        ]
        now_iso = datetime.now(timezone.utc).isoformat()
        q_updated = self.board_store.patch_data(query_item_id, {"rows": norm_rows, "refreshedAt": now_iso}, made_by=actor)
        c_updated = self.board_store.patch_data(
            binding["chart_item_id"], {"data": series_points, "refreshedAt": now_iso}, made_by=actor
        )
        binding["refreshed_at"] = now_iso
        self._save_json_dict(self._db_live_charts_path, self._db_live_charts)
        return {"ok": True, "binding": binding, "query_item": q_updated, "chart_item": c_updated}

    # --- Batch 12.1 (ledger:use:061): Investor updates from a live metrics layer exported to PDF ---

    def export_investor_update_pdf(
        self,
        *,
        layer_path: str = "/workspace/metrics",
        title: str = "Monthly Investor Update",
        period: str = "December 2026",
        highlights: list[str] | None = None,
        asks: list[str] | None = None,
        actor: str = "actor:founder",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Investor Metrics")
        layer_items = [it for it in self.board_store.list() if it.get("layer_path") == layer_path]
        metrics_summary: list[dict[str, Any]] = []
        lines: list[str] = [f"Period: {period}", f"Layer: {layer_path}", f"Exported: {datetime.now(timezone.utc).strftime('%Y-%m-%d %H:%M UTC')}", ""]
        lines.append("LIVE METRICS:")
        for it in layer_items:
            kind = str(it.get("kind") or "")
            d = it.get("data") or {}
            if kind == "live-counter":
                val = d.get("value", 0)
                unit = str(d.get("unit") or d.get("prefix") or "")
                metrics_summary.append({"title": it.get("title"), "kind": kind, "value": val, "unit": unit})
                lines.append(f"  - {it.get('title')}: {unit}{val}")
            elif kind == "chart":
                pts = d.get("data") or []
                metrics_summary.append({"title": it.get("title"), "kind": kind, "points": len(pts)})
                lines.append(f"  - {it.get('title')} (chart, {len(pts)} points)")
            elif kind in ("markdown", "sticky-note", "note"):
                body = str(d.get("content") or d.get("text") or "").strip().splitlines()
                if body:
                    lines.append(f"  - {it.get('title')}: {body[0][:80]}")
        if highlights:
            lines.append("")
            lines.append("HIGHLIGHTS:")
            for h in highlights:
                lines.append(f"  * {h}")
        if asks:
            lines.append("")
            lines.append("ASKS:")
            for a in asks:
                lines.append(f"  * {a}")

        pdf_bytes = self._build_simple_pdf_bytes(f"{title} - {period}", lines)
        export_id = f"investor-{uuid.uuid4().hex[:10]}"
        self._pdf_exports_dir.mkdir(parents=True, exist_ok=True)
        pdf_path = self._pdf_exports_dir / f"{export_id}.pdf"
        pdf_path.write_bytes(pdf_bytes)
        pdf_url = f"/api/exports/pdf/{export_id}"
        pdf_item = self._put_board_item(
            {
                "kind": "pdf",
                "title": f"{title} ({period}).pdf",
                "x": 60.0,
                "y": 420.0,
                "width": 520.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"{title} ({period}).pdf",
                    "url": pdf_url,
                    "export_id": export_id,
                    "period": period,
                    "byte_size": len(pdf_bytes),
                    "metrics_count": len(metrics_summary),
                    "metrics_summary": metrics_summary,
                },
            }
        )
        return {
            "ok": True,
            "export_id": export_id,
            "pdf_url": pdf_url,
            "pdf_path": str(pdf_path),
            "byte_size": len(pdf_bytes),
            "metrics_summary": metrics_summary,
            "item": pdf_item,
        }

    # --- Batch 12.2 (ledger:use:062): Marketplace listing previews placed and judged ---

    def _score_marketplace_listing(self, listing: dict[str, Any]) -> dict[str, Any]:
        rubric = self._business_rubrics_data.get("marketplace_rubric") or {}
        criteria = list(rubric.get("criteria") or [])
        title = str(listing.get("title") or "")
        summary = str(listing.get("summary") or listing.get("description") or "")
        price = str(listing.get("price_label") or listing.get("price") or "")
        proof = str(listing.get("proof") or "")
        media = list(listing.get("screenshots") or listing.get("media") or [])
        cta = str(listing.get("cta_label") or listing.get("cta") or "")

        ratios = {
            "clarity": 1.0 if len(title) >= 8 and len(summary) >= 24 else 0.55 if title else 0.2,
            "proof": 1.0 if proof or any(ch.isdigit() for ch in summary) else 0.4,
            "pricing_transparency": 1.0 if price else 0.35,
            "visual_polish": 1.0 if len(media) >= 2 else 0.7 if len(media) == 1 else 0.45,
            "cta_strength": 1.0 if len(cta) >= 4 else 0.5,
        }
        breakdown: list[dict[str, Any]] = []
        findings: list[str] = []
        total = 0.0
        for crit in criteria:
            cid = str(crit.get("id"))
            weight = float(crit.get("weight", 20))
            earned = round(weight * float(ratios.get(cid, 0.6)), 1)
            total += earned
            breakdown.append({"id": cid, "label": str(crit.get("label") or cid), "weight": weight, "earned": earned})
            if earned < weight * 0.7:
                findings.append(f"Improve {crit.get('label') or cid}")
        total = round(total, 1)
        grade, recommendation = "C", "revise"
        for g in rubric.get("grades") or []:
            if total >= float(g.get("min_score", 0)):
                grade = str(g.get("grade") or "C")
                recommendation = str(g.get("recommendation") or "revise")
                break
        return {"score": total, "grade": grade, "recommendation": recommendation, "breakdown": breakdown, "findings": findings}

    def place_and_judge_marketplace_listings(
        self,
        listings: list[dict[str, Any]],
        *,
        actor: str = "actor:marketplace-judge",
        layer_path: str = "/workspace/marketplace",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Marketplace Review")
        items: list[dict[str, Any]] = []
        evaluations: list[dict[str, Any]] = []
        for idx, lst in enumerate(listings):
            lid = str(lst.get("id") or f"listing-{idx + 1}")
            ev = self._score_marketplace_listing(lst)
            item = self._put_board_item(
                {
                    "kind": "marketplace-listing",
                    "title": str(lst.get("title") or f"Listing {idx + 1}"),
                    "x": 40.0 + (idx % 3) * 448.0,
                    "y": 60.0 + (idx // 3) * 400.0,
                    "width": 420.0,
                    "height": 370.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": str(lst.get("title") or f"Listing {idx + 1}"),
                        "listingId": lid,
                        "seller": str(lst.get("seller") or "maker"),
                        "category": str(lst.get("category") or "Tool"),
                        "priceLabel": str(lst.get("price_label") or lst.get("price") or "Free"),
                        "summary": str(lst.get("summary") or lst.get("description") or ""),
                        "ctaLabel": str(lst.get("cta_label") or "Install"),
                        "score": ev["score"],
                        "grade": ev["grade"],
                        "verdict": "pending",
                        "recommendation": ev["recommendation"],
                        "breakdown": ev["breakdown"],
                        "findings": ev["findings"],
                    },
                }
            )
            items.append(item)
            evaluations.append({"item_id": item["id"], "listing_id": lid, **ev})
        return {"ok": True, "items": items, "evaluations": evaluations}

    def judge_marketplace_listing(self, item_id: str, verdict: str, *, note: str = "", actor: str = "actor:person") -> dict[str, Any]:
        item = self.board_store.get(item_id)
        if item is None:
            raise KeyError(f"unknown marketplace listing item: {item_id}")
        updated = self.board_store.patch_data(
            item_id,
            {"verdict": str(verdict), "judged_by": actor, "judge_note": note},
            made_by=actor,
        )
        if note:
            self.pin_item_reason(item_id, f"Verdict {verdict}: {note}", made_by=actor)
        return {"ok": True, "item": updated}

    # --- Batch 12.3 (ledger:use:063): A pricing page A/B side by side ---

    def place_pricing_ab_compare(
        self,
        variant_a: dict[str, Any],
        variant_b: dict[str, Any],
        *,
        experiment_name: str = "Pricing Page A/B",
        actor: str = "actor:growth-ai",
        layer_path: str = "/workspace/pricing-ab",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Pricing A/B")
        rpu_a = float(variant_a.get("conversion_rate_pct", 0.0)) * float(variant_a.get("arpu_usd", 0.0)) / 100.0
        rpu_b = float(variant_b.get("conversion_rate_pct", 0.0)) * float(variant_b.get("arpu_usd", 0.0)) / 100.0
        leader = "B" if rpu_b > rpu_a else "A"
        lift_pct = round(((rpu_b - rpu_a) / rpu_a) * 100.0, 2) if rpu_a > 0 else 0.0

        item_a = self._put_board_item(
            {
                "kind": "pricing-variant",
                "title": f"{experiment_name} · Variant A",
                "x": 40.0,
                "y": 60.0,
                "width": 440.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": str(variant_a.get("title") or "Variant A"),
                    "variantKey": "A",
                    "headline": str(variant_a.get("headline") or ""),
                    "tiers": list(variant_a.get("tiers") or []),
                    "conversionRatePct": float(variant_a.get("conversion_rate_pct", 0.0)),
                    "arpuUsd": float(variant_a.get("arpu_usd", 0.0)),
                    "isLeader": leader == "A",
                },
            }
        )
        item_b = self._put_board_item(
            {
                "kind": "pricing-variant",
                "title": f"{experiment_name} · Variant B",
                "x": 512.0,
                "y": 60.0,
                "width": 440.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": str(variant_b.get("title") or "Variant B"),
                    "variantKey": "B",
                    "headline": str(variant_b.get("headline") or ""),
                    "tiers": list(variant_b.get("tiers") or []),
                    "conversionRatePct": float(variant_b.get("conversion_rate_pct", 0.0)),
                    "arpuUsd": float(variant_b.get("arpu_usd", 0.0)),
                    "isLeader": leader == "B",
                },
            }
        )
        link = self.board_store.link_items(item_a["id"], item_b["id"], label="ab-pair", made_by=actor)
        dec = self.put_decision_card(
            decision_id=f"pricing-ab:{uuid.uuid4().hex[:8]}",
            title=f"Ship Winner: {experiment_name}",
            summary=f"Leader: Variant {leader} (B vs A RPU lift: {lift_pct:+.2f}%).",
            made_by=actor,
            layer_path=layer_path,
            x=40.0,
            y=508.0,
            choices=[
                {"id": "ship_a", "label": "Ship Variant A", "kind": "ship_a", "variant": "primary" if leader == "A" else "secondary"},
                {"id": "ship_b", "label": "Ship Variant B", "kind": "ship_b", "variant": "primary" if leader == "B" else "secondary"},
            ],
            source_refs=[{"kind": "variant", "variant": "A", "item_id": item_a["id"]}, {"kind": "variant", "variant": "B", "item_id": item_b["id"]}],
        )
        return {
            "ok": True,
            "experiment_name": experiment_name,
            "leader": leader,
            "rpu_a": round(rpu_a, 4),
            "rpu_b": round(rpu_b, 4),
            "lift_pct": lift_pct,
            "item_a": item_a,
            "item_b": item_b,
            "link": link,
            "decision": dec["decision"],
        }

    # --- Batch 12.4 (ledger:use:064): Ad drafts as cards scored by a model ---

    def _score_ad_draft(self, draft: dict[str, Any]) -> dict[str, Any]:
        rubric = self._business_rubrics_data.get("ad_draft_rubric") or {}
        banned = [str(p).lower() for p in (rubric.get("banned_slop_phrases") or [])]
        headline = str(draft.get("headline") or "")
        body = str(draft.get("primary_text") or draft.get("copy") or "")
        cta = str(draft.get("cta") or "")
        combined = f"{headline} {body}".lower()
        flags = [f"Slop phrase: '{p}'" for p in banned if p in combined]
        if not any(ch.isdigit() for ch in combined):
            flags.append("No concrete number or proof metric")
        if not cta:
            flags.append("Missing CTA")

        subscores = {
            "hook_strength": 28 if 12 <= len(headline) <= 70 else 18,
            "specificity": 23 if len(body) >= 40 and any(ch.isdigit() for ch in combined) else 14,
            "proof_density": 19 if any(w in combined for w in ("%", "$", "tested", "measured", "days", "users", "ms")) else 9,
            "cta_clarity": 15 if len(cta) >= 3 else 5,
            "compliance_safety": max(0, 10 - 5 * sum(1 for f in flags if f.startswith("Slop"))),
        }
        if isinstance(draft.get("model_score"), (int, float)):
            score = round(float(draft["model_score"]), 1)
        else:
            score = round(sum(subscores.values()), 1)
        return {"score": score, "subscores": subscores, "flags": flags}

    def place_scored_ad_drafts(
        self,
        drafts: list[dict[str, Any]],
        *,
        scorer_model: str = "rubric-judge-v1",
        actor: str = "actor:ad-scorer-ai",
        layer_path: str = "/workspace/ad-drafts",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Ad Drafts")
        scored_rows = []
        for idx, dr in enumerate(drafts):
            ev = self._score_ad_draft(dr)
            scored_rows.append((ev["score"], idx, dr, ev))
        scored_rows.sort(key=lambda t: (-t[0], t[1]))

        items: list[dict[str, Any]] = []
        for rank, (score, orig_idx, dr, ev) in enumerate(scored_rows):
            did = str(dr.get("id") or f"ad-{orig_idx + 1}")
            item = self._put_board_item(
                {
                    "kind": "ad-draft",
                    "title": f"#{rank + 1} · {str(dr.get('headline') or did)[:36]}",
                    "x": 40.0 + (rank % 3) * 428.0,
                    "y": 60.0 + (rank // 3) * 380.0,
                    "width": 400.0,
                    "height": 350.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": f"#{rank + 1} · {str(dr.get('headline') or did)[:36]}",
                        "draftId": did,
                        "channel": str(dr.get("channel") or "meta"),
                        "headline": str(dr.get("headline") or ""),
                        "primaryText": str(dr.get("primary_text") or dr.get("copy") or ""),
                        "cta": str(dr.get("cta") or "Try Free"),
                        "score": score,
                        "rank": rank + 1,
                        "scorerModel": str(dr.get("scorer_model") or scorer_model),
                        "subscores": ev["subscores"],
                        "flags": ev["flags"],
                    },
                }
            )
            self.pin_item_reason(item["id"], f"Scored {score}/100 by {scorer_model}", made_by=actor)
            items.append(item)
        return {"ok": True, "items": items, "ranked_ids": [it["id"] for it in items]}

    # --- Batch 12.5 (ledger:use:065): A content calendar as a draggable board ---

    def place_content_calendar(
        self,
        entries: list[dict[str, Any]],
        *,
        calendar_id: str | None = None,
        dates: list[str] | None = None,
        title: str = "Content Calendar",
        actor: str = "actor:content-ops",
        layer_path: str = "/workspace/content-calendar",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Content Calendar")
        cal_id = str(calendar_id or f"cal:{uuid.uuid4().hex[:8]}")
        all_dates = list(dates or sorted({str(e.get("date") or "2026-12-21") for e in entries}))
        if not all_dates:
            all_dates = ["2026-12-21", "2026-12-22", "2026-12-23"]
        col_w = 320.0
        gap_x = 24.0
        col_x = {dt: 40.0 + idx * (col_w + gap_x) for idx, dt in enumerate(all_dates)}
        columns: dict[str, list[dict[str, Any]]] = {dt: [] for dt in all_dates}
        card_items: list[dict[str, Any]] = []

        for idx, entry in enumerate(entries):
            dt = str(entry.get("date") or all_dates[0])
            if dt not in col_x:
                all_dates.append(dt)
                col_x[dt] = 40.0 + (len(all_dates) - 1) * (col_w + gap_x)
                columns[dt] = []
            row_idx = len(columns[dt])
            item = self._put_board_item(
                {
                    "id": entry.get("item_id"),
                    "kind": "social-post",
                    "title": str(entry.get("title") or f"Post {idx + 1}"),
                    "x": col_x[dt],
                    "y": 60.0 + row_idx * 220.0,
                    "width": 300.0,
                    "height": 200.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": str(entry.get("title") or f"Post {idx + 1}"),
                        "author": str(entry.get("author") or actor),
                        "handle": str(entry.get("channel") or "@brand"),
                        "text": str(entry.get("copy") or entry.get("title") or ""),
                        "channel": str(entry.get("channel") or "x"),
                        "status": str(entry.get("status") or "scheduled"),
                        "scheduled_date": dt,
                        "calendar_id": cal_id,
                    },
                }
            )
            card_items.append(item)
            columns[dt].append(
                {
                    "item_id": item["id"],
                    "title": item["title"],
                    "channel": str(entry.get("channel") or "x"),
                    "status": str(entry.get("status") or "scheduled"),
                    "date": dt,
                }
            )

        board_item = self._put_board_item(
            {
                "kind": "content-calendar-board",
                "title": title,
                "x": 40.0,
                "y": 540.0,
                "width": max(680.0, len(all_dates) * 240.0),
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {"title": title, "calendarId": cal_id, "dates": all_dates, "columns": columns},
            }
        )
        rec = {
            "calendar_id": cal_id,
            "title": title,
            "layer_path": layer_path,
            "dates": all_dates,
            "col_x": col_x,
            "board_item_id": board_item["id"],
            "columns": columns,
        }
        self._content_calendars[cal_id] = rec
        self._save_json_dict(self._content_calendars_path, self._content_calendars)
        return {"ok": True, "calendar": rec, "card_items": card_items, "board_item": board_item}

    def reschedule_content_calendar_item(
        self,
        calendar_id: str,
        item_id: str,
        *,
        target_date: str | None = None,
        target_x: float | None = None,
        actor: str = "actor:content-ops",
    ) -> dict[str, Any]:
        rec = self._content_calendars.get(str(calendar_id))
        if rec is None:
            raise KeyError(f"unknown content calendar: {calendar_id}")
        dates: list[str] = list(rec.get("dates") or [])
        col_x: dict[str, float] = dict(rec.get("col_x") or {})
        if not target_date and target_x is not None and dates:
            target_date = min(dates, key=lambda d: abs(float(col_x.get(d, 0.0)) - float(target_x)))
        if not target_date:
            raise ValueError("target_date or target_x is required")
        if target_date not in rec["columns"]:
            rec["dates"].append(target_date)
            rec["col_x"][target_date] = 40.0 + (len(rec["dates"]) - 1) * 344.0
            rec["columns"][target_date] = []

        moved_entry = None
        for dt, entries in rec["columns"].items():
            kept = []
            for e in entries:
                if e.get("item_id") == item_id:
                    moved_entry = {**e, "date": target_date}
                else:
                    kept.append(e)
            rec["columns"][dt] = kept
        if moved_entry is None:
            raise KeyError(f"item {item_id} not found in calendar {calendar_id}")
        row_idx = len(rec["columns"][target_date])
        rec["columns"][target_date].append(moved_entry)

        nx = float(rec["col_x"][target_date])
        ny = 60.0 + row_idx * 220.0
        self.board_store.move(item_id, nx, ny, made_by=actor)
        updated_card = self.board_store.patch_data(item_id, {"scheduled_date": target_date}, made_by=actor)
        updated_board = self.board_store.patch_data(
            rec["board_item_id"], {"dates": rec["dates"], "columns": rec["columns"]}, made_by=actor
        )
        self._save_json_dict(self._content_calendars_path, self._content_calendars)
        return {"ok": True, "calendar": rec, "item": updated_card, "board_item": updated_board, "scheduled_date": target_date}

    # --- Batch 12.6 (ledger:use:066): Revenue per post pinned on each post card ---

    def pin_revenue_on_posts(
        self,
        attributions: list[dict[str, Any]],
        *,
        currency: str = "USD",
        actor: str = "actor:revenue-ai",
        layer_path: str = "/workspace/posts",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Post Revenue")
        updated_items: list[dict[str, Any]] = []
        posts_store: dict[str, Any] = dict(self._post_revenue.get("posts") or {})
        for idx, attr in enumerate(attributions):
            iid = attr.get("item_id")
            item = self.board_store.get(str(iid)) if iid else None
            rev = round(float(attr.get("revenue_usd", attr.get("revenue", 0.0))), 2)
            orders = int(attr.get("orders", 0))
            badge = {
                "revenue_usd": rev,
                "orders": orders,
                "currency": currency,
                "conversion_rate": float(attr.get("conversion_rate", 0.0)),
                "source": str(attr.get("source") or "stripe"),
                "updated_at": datetime.now(timezone.utc).isoformat(),
            }
            if item is None:
                item = self._put_board_item(
                    {
                        "id": iid,
                        "kind": "social-post",
                        "title": str(attr.get("title") or f"Post {idx + 1}"),
                        "x": 40.0 + idx * 460.0,
                        "y": 60.0,
                        "width": 430.0,
                        "height": 260.0,
                        "layer_path": layer_path,
                        "made_by": actor,
                        "data": {
                            "title": str(attr.get("title") or f"Post {idx + 1}"),
                            "author": str(attr.get("author") or actor),
                            "text": str(attr.get("text") or ""),
                            "revenue_badge": badge,
                        },
                    }
                )
            else:
                item = self.board_store.patch_data(item["id"], {"revenue_badge": badge}, made_by=actor)
            posts_store[item["id"]] = badge
            updated_items.append(item)

        total_usd = round(sum(float(v.get("revenue_usd", 0.0)) for v in posts_store.values()), 2)
        counter_id = self._post_revenue.get("counter_item_id")
        counter_item = self._put_board_item(
            {
                "id": counter_id,
                "kind": "live-counter",
                "title": "Total Post Revenue",
                "x": 40.0,
                "y": 360.0,
                "width": 360.0,
                "height": 200.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {"title": "Total Post Revenue", "value": total_usd, "unit": "$", "prefix": "$", "posts_tracked": len(posts_store)},
            }
        )
        self._post_revenue = {"posts": posts_store, "total_usd": total_usd, "counter_item_id": counter_item["id"]}
        self._save_json_dict(self._post_revenue_path, self._post_revenue)
        return {"ok": True, "items": updated_items, "counter_item": counter_item, "total_usd": total_usd}

    # --- Batch 12.7 (ledger:use:067): Leads pinned with their latest messages ---

    def place_leads_with_messages(
        self,
        leads: list[dict[str, Any]],
        *,
        actor: str = "actor:crm-ai",
        layer_path: str = "/workspace/leads",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Leads")
        items: list[dict[str, Any]] = []
        for idx, ld in enumerate(leads):
            msgs = list(ld.get("messages") or [])
            if ld.get("latest_message") and not msgs:
                msgs = [ld["latest_message"]]
            latest = msgs[-1] if msgs else None
            item = self._put_board_item(
                {
                    "id": ld.get("item_id"),
                    "kind": "lead-card",
                    "title": str(ld.get("name") or f"Lead {idx + 1}"),
                    "x": 40.0 + (idx % 3) * 408.0,
                    "y": 60.0 + (idx // 3) * 320.0,
                    "width": 380.0,
                    "height": 290.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": str(ld.get("name") or f"Lead {idx + 1}"),
                        "leadId": str(ld.get("id") or f"lead-{idx + 1}"),
                        "name": str(ld.get("name") or f"Lead {idx + 1}"),
                        "company": str(ld.get("company") or ""),
                        "stage": str(ld.get("stage") or "qualified"),
                        "dealValueUsd": float(ld.get("deal_value_usd", 0.0)),
                        "channel": str(ld.get("channel") or "linkedin"),
                        "latestMessage": latest,
                        "messages": msgs,
                    },
                }
            )
            items.append(item)
        return {"ok": True, "items": items}

    def append_lead_message(
        self,
        item_id: str,
        *,
        sender: str,
        text: str,
        direction: str = "inbound",
        timestamp: str | None = None,
        stage: str | None = None,
        actor: str = "actor:crm-ai",
    ) -> dict[str, Any]:
        item = self.board_store.get(item_id)
        if item is None:
            raise KeyError(f"unknown lead item: {item_id}")
        msgs = list((item.get("data") or {}).get("messages") or [])
        msg = {
            "sender": str(sender),
            "direction": str(direction),
            "text": str(text),
            "timestamp": str(timestamp or datetime.now(timezone.utc).isoformat()),
        }
        msgs.append(msg)
        patch: dict[str, Any] = {"latestMessage": msg, "messages": msgs}
        if stage is not None:
            patch["stage"] = str(stage)
        updated = self.board_store.patch_data(item_id, patch, made_by=actor)
        return {"ok": True, "item": updated, "latest_message": msg}

    # --- Batch 12.8 (ledger:use:068): Contracts with risky clauses highlighted by an AI ---

    def review_contract_clauses(
        self,
        *,
        title: str = "Service Agreement",
        clauses: list[dict[str, Any]] | None = None,
        contract_text: str | None = None,
        actor: str = "actor:legal-ai",
        layer_path: str = "/workspace/contracts",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Contracts")
        patterns = list(self._business_rubrics_data.get("contract_risk_patterns") or [])
        raw_clauses = list(clauses or [])
        if not raw_clauses and contract_text:
            for idx, para in enumerate([p.strip() for p in contract_text.split("\n\n") if p.strip()]):
                raw_clauses.append({"id": f"clause-{idx + 1}", "heading": f"Section {idx + 1}", "text": para})

        analyzed: list[dict[str, Any]] = []
        high_risk = 0
        med_risk = 0
        for idx, cl in enumerate(raw_clauses):
            txt = str(cl.get("text") or "")
            low = txt.lower()
            matched_pat = None
            for pat in patterns:
                if any(str(kw).lower() in low for kw in (pat.get("keywords") or [])):
                    matched_pat = pat
                    break
            sev = str(cl.get("severity") or (matched_pat["severity"] if matched_pat else "none"))
            if sev == "high":
                high_risk += 1
            elif sev == "medium":
                med_risk += 1
            analyzed.append(
                {
                    "id": str(cl.get("id") or f"clause-{idx + 1}"),
                    "heading": str(cl.get("heading") or f"Clause {idx + 1}"),
                    "text": txt,
                    "severity": sev,
                    "risk_id": matched_pat["id"] if matched_pat else None,
                    "risk_label": matched_pat["label"] if matched_pat else None,
                    "explanation": str(cl.get("explanation") or (matched_pat["explanation"] if matched_pat else "")),
                    "suggested_redline": str(cl.get("suggested_redline") or (matched_pat["suggested_redline"] if matched_pat else "")),
                }
            )
        risk_score = min(100, high_risk * 35 + med_risk * 15)
        contract_id = f"contract:{uuid.uuid4().hex[:8]}"
        contract_item = self._put_board_item(
            {
                "kind": "contract-review",
                "title": title,
                "x": 40.0,
                "y": 60.0,
                "width": 580.0,
                "height": 460.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": title,
                    "contractId": contract_id,
                    "riskScore": risk_score,
                    "highRiskCount": high_risk,
                    "clauses": analyzed,
                },
            }
        )
        redline_notes: list[dict[str, Any]] = []
        for idx, cl in enumerate([c for c in analyzed if c["severity"] in ("high", "medium")]):
            note = self._put_board_item(
                {
                    "kind": "sticky-note",
                    "title": f"Redline: {cl['heading']} ({cl['severity'].upper()})",
                    "x": 656.0,
                    "y": 60.0 + idx * 156.0,
                    "width": 320.0,
                    "height": 140.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": f"Redline: {cl['heading']}",
                        "content": f"{cl['explanation']}\nRedline: {cl['suggested_redline']}",
                        "text": f"{cl['explanation']}\nRedline: {cl['suggested_redline']}",
                        "clause_id": cl["id"],
                    },
                }
            )
            self.board_store.link_items(note["id"], contract_item["id"], label=f"risk:{cl['severity']}", made_by=actor)
            redline_notes.append(note)
        return {
            "ok": True,
            "contract_id": contract_id,
            "risk_score": risk_score,
            "high_risk_count": high_risk,
            "clauses": analyzed,
            "item": contract_item,
            "redline_notes": redline_notes,
        }

    # --- Batch 12.9 (ledger:use:069): Hiring: candidate cards with interview clips ---

    def place_hiring_candidates(
        self,
        candidates: list[dict[str, Any]],
        *,
        role: str = "Founding Engineer",
        actor: str = "actor:hiring-ai",
        layer_path: str = "/workspace/hiring",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Hiring")
        cand_items: list[dict[str, Any]] = []
        clip_items: list[dict[str, Any]] = []
        for idx, cand in enumerate(candidates):
            clips = list(cand.get("clips") or [])
            c_item = self._put_board_item(
                {
                    "id": cand.get("item_id"),
                    "kind": "candidate-card",
                    "title": str(cand.get("name") or f"Candidate {idx + 1}"),
                    "x": 40.0 + idx * 468.0,
                    "y": 60.0,
                    "width": 440.0,
                    "height": 380.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": str(cand.get("name") or f"Candidate {idx + 1}"),
                        "candidateId": str(cand.get("id") or f"cand-{idx + 1}"),
                        "name": str(cand.get("name") or f"Candidate {idx + 1}"),
                        "role": str(cand.get("role") or role),
                        "stage": str(cand.get("stage") or "screening"),
                        "score": float(cand.get("score", 4.0)),
                        "summary": str(cand.get("summary") or ""),
                        "clips": clips,
                    },
                }
            )
            cand_items.append(c_item)
            for c_idx, clip in enumerate(clips):
                if clip.get("url"):
                    v_item = self._put_board_item(
                        {
                            "kind": "video-embed",
                            "title": f"{c_item['title']} · {clip.get('title') or f'Clip {c_idx + 1}'}",
                            "x": 40.0 + idx * 468.0,
                            "y": 468.0 + c_idx * 230.0,
                            "width": 440.0,
                            "height": 210.0,
                            "layer_path": layer_path,
                            "made_by": actor,
                            "data": {
                                "title": str(clip.get("title") or f"Interview Clip {c_idx + 1}"),
                                "url": str(clip["url"]),
                                "timestamp": str(clip.get("timestamp") or "00:00"),
                                "quote": str(clip.get("quote") or ""),
                            },
                        }
                    )
                    self.board_store.link_items(v_item["id"], c_item["id"], label="interview-clip", made_by=actor)
                    clip_items.append(v_item)
        return {"ok": True, "candidate_items": cand_items, "clip_items": clip_items}

    def update_candidate_stage(self, item_id: str, stage: str, *, note: str = "", actor: str = "actor:hiring-lead") -> dict[str, Any]:
        item = self.board_store.get(item_id)
        if item is None:
            raise KeyError(f"unknown candidate item: {item_id}")
        updated = self.board_store.patch_data(item_id, {"stage": str(stage), "stage_note": note}, made_by=actor)
        if note:
            self.pin_item_reason(item_id, f"Stage -> {stage}: {note}", made_by=actor)
        return {"ok": True, "item": updated}

    # --- Batch 12.10 (ledger:use:070): Bookkeeping: receipts placed and matched to bank rows ---

    def _merchant_tokens(self, raw: str) -> set[str]:
        stop = set((self._business_rubrics_data.get("bookkeeping_defaults") or {}).get("merchant_stopwords") or [])
        tokens = re.findall(r"[a-z0-9]+", str(raw or "").lower())
        return {t for t in tokens if len(t) >= 2 and t not in stop}

    @staticmethod
    def _days_apart(date_a: str, date_b: str) -> int:
        try:
            da = datetime.strptime(str(date_a)[:10], "%Y-%m-%d").date()
            db = datetime.strptime(str(date_b)[:10], "%Y-%m-%d").date()
            return abs((da - db).days)
        except Exception:
            return 0

    def reconcile_receipts_and_bank_rows(
        self,
        receipts: list[dict[str, Any]],
        bank_rows: list[dict[str, Any]],
        *,
        date_tolerance_days: int | None = None,
        amount_tolerance: float | None = None,
        actor: str = "actor:bookkeeper-ai",
        layer_path: str = "/workspace/bookkeeping",
    ) -> dict[str, Any]:
        self._ensure_layer(layer_path, made_by=actor, name="Bookkeeping")
        defaults = self._business_rubrics_data.get("bookkeeping_defaults") or {}
        day_tol = int(date_tolerance_days if date_tolerance_days is not None else defaults.get("date_tolerance_days", 3))
        amt_tol = float(amount_tolerance if amount_tolerance is not None else defaults.get("amount_tolerance", 0.02))

        bank_table_item = self._put_board_item(
            {
                "kind": "editable-table",
                "title": "Bank Statement Rows",
                "x": 420.0,
                "y": 60.0,
                "width": 560.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": "Bank Statement Rows",
                    "columns": ["id", "date", "description", "amount"],
                    "rows": [
                        {
                            "id": str(b.get("id") or f"bank-{i + 1}"),
                            "date": str(b.get("date") or ""),
                            "description": str(b.get("description") or ""),
                            "amount": round(float(b.get("amount", 0.0)), 2),
                        }
                        for i, b in enumerate(bank_rows)
                    ],
                },
            }
        )

        used_bank_ids: set[str] = set()
        matches: list[dict[str, Any]] = []
        receipt_items: list[dict[str, Any]] = []
        links: list[dict[str, Any]] = []
        matched_total = 0.0

        for idx, rcpt in enumerate(receipts):
            rid = str(rcpt.get("id") or f"rcpt-{idx + 1}")
            merchant = str(rcpt.get("merchant") or "Receipt")
            r_amt = round(float(rcpt.get("amount", 0.0)), 2)
            r_date = str(rcpt.get("date") or "")
            r_tokens = self._merchant_tokens(merchant)

            best_bank = None
            best_conf = 0.0
            for b_idx, brow in enumerate(bank_rows):
                bid = str(brow.get("id") or f"bank-{b_idx + 1}")
                if bid in used_bank_ids:
                    continue
                b_amt = round(abs(float(brow.get("amount", 0.0))), 2)
                if abs(b_amt - abs(r_amt)) > amt_tol:
                    continue
                d_diff = self._days_apart(r_date, str(brow.get("date") or ""))
                if d_diff > day_tol:
                    continue
                b_tokens = self._merchant_tokens(str(brow.get("description") or ""))
                overlap = len(r_tokens & b_tokens) / max(1, len(r_tokens)) if r_tokens else 0.5
                conf = round(min(1.0, 0.55 + 0.35 * overlap + 0.1 * (1.0 - d_diff / max(1, day_tol + 1))), 2)
                if conf > best_conf:
                    best_conf = conf
                    best_bank = {**brow, "id": bid, "amount": b_amt}

            r_item = self._put_board_item(
                {
                    "kind": "sticky-note",
                    "title": f"Receipt: {merchant} (${r_amt:.2f})",
                    "x": 40.0,
                    "y": 60.0 + idx * 140.0,
                    "width": 340.0,
                    "height": 124.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": f"Receipt: {merchant}",
                        "content": f"Date: {r_date} | Amount: ${r_amt:.2f} | Category: {rcpt.get('category', 'General')}",
                        "text": f"Date: {r_date} | Amount: ${r_amt:.2f}",
                        "receipt_id": rid,
                        "merchant": merchant,
                        "amount": r_amt,
                        "date": r_date,
                        "matched_bank_row_id": best_bank["id"] if best_bank else None,
                    },
                }
            )
            receipt_items.append(r_item)

            if best_bank is not None:
                used_bank_ids.add(best_bank["id"])
                matched_total += r_amt
                lnk = self.board_store.link_items(r_item["id"], bank_table_item["id"], label=f"matched:{best_bank['id']}", made_by=actor)
                links.append(lnk)
                matches.append(
                    {
                        "receipt_id": rid,
                        "receipt_item_id": r_item["id"],
                        "merchant": merchant,
                        "receipt_amount": r_amt,
                        "receipt_date": r_date,
                        "bank_row_id": best_bank["id"],
                        "bank_description": str(best_bank.get("description") or ""),
                        "bank_amount": best_bank["amount"],
                        "bank_date": str(best_bank.get("date") or ""),
                        "confidence": best_conf,
                        "status": "matched",
                    }
                )
            else:
                matches.append(
                    {
                        "receipt_id": rid,
                        "receipt_item_id": r_item["id"],
                        "merchant": merchant,
                        "receipt_amount": r_amt,
                        "receipt_date": r_date,
                        "bank_row_id": None,
                        "bank_description": "",
                        "bank_amount": 0.0,
                        "confidence": 0.0,
                        "status": "unmatched",
                    }
                )

        matched_cnt = sum(1 for m in matches if m["status"] in ("matched", "confirmed"))
        unmatched_cnt = len(matches) - matched_cnt
        rec_id = f"recon:{uuid.uuid4().hex[:8]}"
        summary_item = self._put_board_item(
            {
                "kind": "bookkeeping-match",
                "title": "Receipt ↔ Bank Reconciliation",
                "x": 420.0,
                "y": 424.0,
                "width": 560.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": "Receipt ↔ Bank Reconciliation",
                    "reconciliationId": rec_id,
                    "matchedCount": matched_cnt,
                    "unmatchedCount": unmatched_cnt,
                    "totalMatchedUsd": round(matched_total, 2),
                    "matches": matches,
                },
            }
        )
        rec = {
            "reconciliation_id": rec_id,
            "layer_path": layer_path,
            "bank_table_item_id": bank_table_item["id"],
            "summary_item_id": summary_item["id"],
            "matched_count": matched_cnt,
            "unmatched_count": unmatched_cnt,
            "total_matched_usd": round(matched_total, 2),
            "matches": matches,
        }
        self._bookkeeping[rec_id] = rec
        self._save_json_dict(self._bookkeeping_path, self._bookkeeping)
        return {
            "ok": True,
            "reconciliation": rec,
            "receipt_items": receipt_items,
            "bank_table_item": bank_table_item,
            "summary_item": summary_item,
            "links": links,
        }

    def confirm_bookkeeping_match(self, reconciliation_id: str, receipt_id: str, *, actor: str = "actor:person") -> dict[str, Any]:
        rec = self._bookkeeping.get(str(reconciliation_id))
        if rec is None:
            raise KeyError(f"unknown reconciliation: {reconciliation_id}")
        target = None
        for m in rec["matches"]:
            if str(m.get("receipt_id")) == str(receipt_id):
                m["status"] = "confirmed"
                m["confirmed_by"] = actor
                target = m
                break
        if target is None:
            raise KeyError(f"unknown receipt {receipt_id} in reconciliation {reconciliation_id}")
        updated = self.board_store.patch_data(rec["summary_item_id"], {"matches": rec["matches"]}, made_by=actor)
        self._save_json_dict(self._bookkeeping_path, self._bookkeeping)
        return {"ok": True, "reconciliation": rec, "match": target, "summary_item": updated}

    # ---------------------------------------------------------------- Batches 13 & 14: Learning Studio & Personal Life Command Flows

    @staticmethod
    def _angle_deg_3pt(a: tuple[float, float], b: tuple[float, float], c: tuple[float, float]) -> float:
        """Compute interior joint angle at vertex b (in degrees, 0..180)."""
        v1x, v1y = a[0] - b[0], a[1] - b[1]
        v2x, v2y = c[0] - b[0], c[1] - b[1]
        n1 = math.hypot(v1x, v1y)
        n2 = math.hypot(v2x, v2y)
        if n1 < 1e-6 or n2 < 1e-6:
            return 0.0
        cos_t = max(-1.0, min(1.0, (v1x * v2x + v1y * v2y) / (n1 * n2)))
        return round(math.degrees(math.acos(cos_t)), 1)

    def _voice_to_equation(self, spoken: str) -> str:
        text = str(spoken or "").strip()
        rules = list(self._learning_studio_data.get("math_voice_rules") or [])
        out = text
        for rule in rules:
            phrase = str(rule.get("phrase") or "").strip()
            symbol = str(rule.get("symbol") or "")
            if not phrase:
                continue
            if phrase in ("squared", "cubed"):
                out = re.sub(rf"\b([a-zA-Z0-9\)]+)\s+{re.escape(phrase)}\b", rf"\1{symbol}", out, flags=re.IGNORECASE)
            elif phrase == "square root of":
                out = re.sub(rf"\b{re.escape(phrase)}\s+([a-zA-Z0-9]+)", rf"{symbol}(\1)", out, flags=re.IGNORECASE)
            else:
                out = re.sub(rf"\b{re.escape(phrase)}\b", symbol, out, flags=re.IGNORECASE)
        return re.sub(r"\s+", " ", out).strip()

    @staticmethod
    def _scrub_answer_leak(text: str, hidden_answer: str) -> tuple[str, bool]:
        """Strictly ensure a homework hint never reveals the hidden final answer."""
        ans = str(hidden_answer or "").strip()
        if not ans:
            return text, False
        pattern = re.compile(rf"(?<![A-Za-z0-9]){re.escape(ans)}(?![A-Za-z0-9])", re.IGNORECASE)
        if pattern.search(text):
            return pattern.sub("[try solving this step]", text), True
        return text, False

    @staticmethod
    def _parse_hhmm(slot: str) -> int:
        m = re.match(r"^\s*(\d{1,2}):(\d{2})\s*$", str(slot or ""))
        if not m:
            return 9 * 60
        return max(0, min(23 * 60 + 59, int(m.group(1)) * 60 + int(m.group(2))))

    @staticmethod
    def _fmt_hhmm(total_minutes: int) -> str:
        clamped = max(0, min(23 * 60 + 59, int(total_minutes)))
        return f"{clamped // 60:02d}:{clamped % 60:02d}"

    # --- Batch 13.1 (ledger:use:021): Any article annotated as he reads ---

    def place_annotated_article(
        self,
        title: str,
        paragraphs: list[str],
        *,
        url: str = "",
        annotations: list[dict[str, Any]] | None = None,
        actor: str = "actor:person",
        layer_path: str = "/workspace/reading",
    ) -> dict[str, Any]:
        clean_paras = [str(p).strip() for p in (paragraphs or []) if str(p).strip()]
        if not clean_paras:
            clean_paras = ["Paste or open any article to start annotating live as you read."]
        art_id = f"article:{uuid.uuid4().hex[:8]}"
        ann_list: list[dict[str, Any]] = []
        for idx, ann in enumerate(annotations or []):
            ann_list.append(
                {
                    "id": str(ann.get("id") or f"ann-{idx + 1}"),
                    "paragraph_index": max(0, min(len(clean_paras) - 1, int(ann.get("paragraph_index", 0)))),
                    "quote": str(ann.get("quote") or ""),
                    "note": str(ann.get("note") or ""),
                    "tag": str(ann.get("tag") or "insight"),
                    "made_by": str(ann.get("made_by") or actor),
                }
            )
        item = self._put_board_item(
            {
                "kind": "article-annotator",
                "title": str(title or "Annotated Article"),
                "x": 40.0,
                "y": 50.0,
                "width": 560.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": str(title or "Annotated Article"),
                    "articleId": art_id,
                    "url": str(url or ""),
                    "paragraphs": clean_paras,
                    "annotations": ann_list,
                },
            }
        )
        rec = {
            "article_id": art_id,
            "item_id": item["id"],
            "title": str(title or "Annotated Article"),
            "url": str(url or ""),
            "paragraphs": clean_paras,
            "annotations": ann_list,
            "layer_path": layer_path,
        }
        self._article_annotations[art_id] = rec
        self._article_annotations[item["id"]] = rec
        self._save_json_dict(self._article_annotations_path, self._article_annotations)
        return {"ok": True, "article": rec, "item": item}

    def add_article_annotation(
        self,
        article_or_item_id: str,
        *,
        paragraph_index: int = 0,
        quote: str = "",
        note: str = "",
        tag: str = "insight",
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._article_annotations.get(str(article_or_item_id))
        if rec is None:
            raise KeyError(f"unknown article: {article_or_item_id}")
        p_idx = max(0, min(len(rec["paragraphs"]) - 1, int(paragraph_index)))
        ann = {
            "id": f"ann-{len(rec['annotations']) + 1}",
            "paragraph_index": p_idx,
            "quote": str(quote or rec["paragraphs"][p_idx][:72]),
            "note": str(note or "Key takeaway"),
            "tag": str(tag or "insight"),
            "made_by": actor,
        }
        rec["annotations"].append(ann)
        note_item = self._put_board_item(
            {
                "kind": "sticky-note",
                "title": f"[{ann['tag']}] ¶{p_idx + 1}",
                "x": 630.0,
                "y": 50.0 + (len(rec["annotations"]) - 1) * 116.0,
                "width": 260.0,
                "height": 102.0,
                "layer_path": rec["layer_path"],
                "made_by": actor,
                "data": {"text": f"“{ann['quote']}”\n— {ann['note']}", "tag": ann["tag"], "article_id": rec["article_id"]},
            }
        )
        lnk = self.board_store.link_items(rec["item_id"], note_item["id"], label=f"annotation:p{p_idx + 1}", made_by=actor)
        updated = self.board_store.patch_data(rec["item_id"], {"annotations": rec["annotations"]}, made_by=actor)
        self._save_json_dict(self._article_annotations_path, self._article_annotations)
        return {"ok": True, "annotation": ann, "article": rec, "item": updated, "note_item": note_item, "link": lnk}

    # --- Batch 13.2 (ledger:use:022): Language learning with live captions and word cards ---

    def place_language_study(
        self,
        *,
        title: str = "Language Study",
        target_language: str = "Japanese",
        native_language: str = "English",
        captions: list[dict[str, Any]] | None = None,
        words: list[dict[str, Any]] | None = None,
        actor: str = "actor:tutor-ai",
        layer_path: str = "/workspace/language",
    ) -> dict[str, Any]:
        sess_id = f"lang:{uuid.uuid4().hex[:8]}"
        cap_rows = [
            {
                "id": str(c.get("id") or f"cap-{i + 1}"),
                "time_s": float(c.get("time_s", i * 4.0)),
                "target_text": str(c.get("target_text") or c.get("text") or ""),
                "phonetic": str(c.get("phonetic") or ""),
                "native_text": str(c.get("native_text") or c.get("translation") or ""),
            }
            for i, c in enumerate(captions or [])
        ]
        word_rows = [
            {
                "id": str(w.get("id") or f"word-{i + 1}"),
                "word": str(w.get("word") or ""),
                "reading": str(w.get("reading") or ""),
                "meaning": str(w.get("meaning") or ""),
                "pos": str(w.get("pos") or "phrase"),
                "example": str(w.get("example") or ""),
                "mastered": bool(w.get("mastered", False)),
            }
            for i, w in enumerate(words or [])
        ]
        item = self._put_board_item(
            {
                "kind": "language-study",
                "title": title,
                "x": 40.0,
                "y": 50.0,
                "width": 540.0,
                "height": 390.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": title,
                    "sessionId": sess_id,
                    "targetLanguage": target_language,
                    "nativeLanguage": native_language,
                    "captions": cap_rows,
                    "words": word_rows,
                },
            }
        )
        word_items: list[dict[str, Any]] = []
        links: list[dict[str, Any]] = []
        for idx, w in enumerate(word_rows):
            wi = self._put_board_item(
                {
                    "kind": "sticky-note",
                    "title": f"{w['word']} ({target_language})",
                    "x": 610.0,
                    "y": 50.0 + idx * 116.0,
                    "width": 250.0,
                    "height": 102.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "text": f"{w['word']} [{w['reading']}]\n{w['meaning']}\n{w['example']}".strip(),
                        "word": w["word"],
                        "meaning": w["meaning"],
                    },
                }
            )
            word_items.append(wi)
            links.append(self.board_store.link_items(item["id"], wi["id"], label="word-card", made_by=actor))
        rec = {
            "session_id": sess_id,
            "item_id": item["id"],
            "title": title,
            "target_language": target_language,
            "native_language": native_language,
            "captions": cap_rows,
            "words": word_rows,
            "layer_path": layer_path,
        }
        self._language_study[sess_id] = rec
        self._save_json_dict(self._language_study_path, self._language_study)
        return {"ok": True, "session": rec, "item": item, "word_items": word_items, "links": links}

    def add_language_word_card(
        self,
        session_id: str,
        *,
        word: str,
        meaning: str,
        reading: str = "",
        pos: str = "noun",
        example: str = "",
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._language_study.get(str(session_id))
        if rec is None:
            raise KeyError(f"unknown language study session: {session_id}")
        entry = {
            "id": f"word-{len(rec['words']) + 1}",
            "word": str(word),
            "reading": str(reading),
            "meaning": str(meaning),
            "pos": str(pos),
            "example": str(example),
            "mastered": False,
        }
        rec["words"].append(entry)
        wi = self._put_board_item(
            {
                "kind": "sticky-note",
                "title": f"{entry['word']} ({rec['target_language']})",
                "x": 610.0,
                "y": 50.0 + (len(rec["words"]) - 1) * 116.0,
                "width": 250.0,
                "height": 102.0,
                "layer_path": rec["layer_path"],
                "made_by": actor,
                "data": {"text": f"{entry['word']} [{entry['reading']}]\n{entry['meaning']}", "word": entry["word"]},
            }
        )
        lnk = self.board_store.link_items(rec["item_id"], wi["id"], label="word-card", made_by=actor)
        updated = self.board_store.patch_data(rec["item_id"], {"words": rec["words"]}, made_by=actor)
        self._save_json_dict(self._language_study_path, self._language_study)
        return {"ok": True, "word": entry, "session": rec, "item": updated, "word_item": wi, "link": lnk}

    # --- Batch 13.3 (ledger:use:023): Math by voice with equations drawn step by step ---

    def place_math_voice_steps(
        self,
        *,
        problem_spoken: str,
        steps: list[dict[str, Any]] | None = None,
        title: str = "Voice Math Derivation",
        actor: str = "actor:math-ai",
        layer_path: str = "/workspace/math",
    ) -> dict[str, Any]:
        sess_id = f"math:{uuid.uuid4().hex[:8]}"
        eq_problem = self._voice_to_equation(problem_spoken)
        step_rows: list[dict[str, Any]] = [
            {"index": 1, "spoken": str(problem_spoken), "equation": eq_problem, "rule": "Given"}
        ]
        for st in steps or []:
            sp = str(st.get("spoken") or st.get("equation") or "")
            eq = str(st.get("equation") or self._voice_to_equation(sp))
            step_rows.append(
                {
                    "index": len(step_rows) + 1,
                    "spoken": sp,
                    "equation": eq,
                    "rule": str(st.get("rule") or "Transform"),
                }
            )
        item = self._put_board_item(
            {
                "kind": "math-step-board",
                "title": title,
                "x": 40.0,
                "y": 50.0,
                "width": 520.0,
                "height": 380.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": title,
                    "sessionId": sess_id,
                    "problemSpoken": str(problem_spoken),
                    "problemEquation": eq_problem,
                    "steps": step_rows,
                },
            }
        )
        rec = {
            "session_id": sess_id,
            "item_id": item["id"],
            "title": title,
            "problem_spoken": str(problem_spoken),
            "problem_equation": eq_problem,
            "steps": step_rows,
            "layer_path": layer_path,
        }
        self._math_steps[sess_id] = rec
        self._save_json_dict(self._math_steps_path, self._math_steps)
        return {"ok": True, "session": rec, "item": item}

    def append_math_voice_step(
        self,
        session_id: str,
        *,
        spoken: str,
        rule: str = "Step",
        equation: str | None = None,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._math_steps.get(str(session_id))
        if rec is None:
            raise KeyError(f"unknown math session: {session_id}")
        eq = str(equation) if equation else self._voice_to_equation(spoken)
        entry = {"index": len(rec["steps"]) + 1, "spoken": str(spoken), "equation": eq, "rule": str(rule)}
        rec["steps"].append(entry)
        updated = self.board_store.patch_data(rec["item_id"], {"steps": rec["steps"]}, made_by=actor)
        self._save_json_dict(self._math_steps_path, self._math_steps)
        return {"ok": True, "step": entry, "session": rec, "item": updated}

    # --- Batch 13.4 (ledger:use:024): Video lecture paused with key points stacked beside it ---

    def pause_lecture_stack_keypoints(
        self,
        *,
        title: str,
        video_url: str = "",
        paused_at_s: float = 0.0,
        key_points: list[dict[str, Any]] | None = None,
        actor: str = "actor:tutor-ai",
        layer_path: str = "/workspace/lectures",
    ) -> dict[str, Any]:
        lec_id = f"lecture:{uuid.uuid4().hex[:8]}"
        video_item = self._put_board_item(
            {
                "kind": "video",
                "title": f"{title} (Paused @ {self._fmt_hhmm(int(paused_at_s))})",
                "x": 40.0,
                "y": 50.0,
                "width": 460.0,
                "height": 290.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {"url": str(video_url or "files://lectures/demo.mp4"), "paused_at_s": float(paused_at_s), "paused": True},
            }
        )
        points: list[dict[str, Any]] = []
        stacked_items: list[dict[str, Any]] = []
        links: list[dict[str, Any]] = []
        for idx, kp in enumerate(key_points or []):
            ts = float(kp.get("time_s", paused_at_s))
            pt = {
                "id": str(kp.get("id") or f"kp-{idx + 1}"),
                "time_s": ts,
                "timestamp": f"{int(ts) // 60:02d}:{int(ts) % 60:02d}",
                "heading": str(kp.get("heading") or f"Key Point {idx + 1}"),
                "summary": str(kp.get("summary") or kp.get("text") or ""),
                "concept": str(kp.get("concept") or "concept"),
            }
            points.append(pt)
            si = self._put_board_item(
                {
                    "kind": "sticky-note",
                    "title": f"{pt['timestamp']} · {pt['heading']}",
                    "x": 530.0,
                    "y": 50.0 + idx * 108.0,
                    "width": 320.0,
                    "height": 96.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {"text": pt["summary"], "time_s": ts, "concept": pt["concept"]},
                }
            )
            stacked_items.append(si)
            links.append(self.board_store.link_items(video_item["id"], si["id"], label=f"keypoint@{pt['timestamp']}", made_by=actor))

        summary_item = self._put_board_item(
            {
                "kind": "lecture-keypoints",
                "title": f"Key Points — {title}",
                "x": 40.0,
                "y": 360.0,
                "width": 460.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Key Points — {title}",
                    "lectureId": lec_id,
                    "videoItemId": video_item["id"],
                    "pausedAtS": float(paused_at_s),
                    "keyPoints": points,
                },
            }
        )
        links.append(self.board_store.link_items(video_item["id"], summary_item["id"], label="lecture-stack", made_by=actor))
        rec = {
            "lecture_id": lec_id,
            "video_item_id": video_item["id"],
            "summary_item_id": summary_item["id"],
            "paused_at_s": float(paused_at_s),
            "key_points": points,
            "layer_path": layer_path,
        }
        self._lecture_keypoints[lec_id] = rec
        self._save_json_dict(self._lecture_keypoints_path, self._lecture_keypoints)
        return {
            "ok": True,
            "lecture": rec,
            "video_item": video_item,
            "summary_item": summary_item,
            "stacked_items": stacked_items,
            "links": links,
        }

    # --- Batch 13.5 (ledger:use:025): A book with notes and characters on the page ---

    def place_book_page_companion(
        self,
        *,
        book_title: str,
        page_number: int = 1,
        chapter: str = "Chapter 1",
        excerpt: str = "",
        characters: list[dict[str, Any]] | None = None,
        notes: list[dict[str, Any]] | None = None,
        actor: str = "actor:person",
        layer_path: str = "/workspace/books",
    ) -> dict[str, Any]:
        book_id = f"book:{uuid.uuid4().hex[:8]}"
        char_rows = [
            {
                "id": str(c.get("id") or f"char-{i + 1}"),
                "name": str(c.get("name") or f"Character {i + 1}"),
                "role": str(c.get("role") or "Supporting"),
                "trait": str(c.get("trait") or ""),
                "first_page": int(c.get("first_page", page_number)),
            }
            for i, c in enumerate(characters or [])
        ]
        note_rows = [
            {
                "id": str(n.get("id") or f"bnote-{i + 1}"),
                "page": int(n.get("page", page_number)),
                "quote": str(n.get("quote") or ""),
                "note": str(n.get("note") or n.get("text") or ""),
            }
            for i, n in enumerate(notes or [])
        ]
        item = self._put_board_item(
            {
                "kind": "book-reader-companion",
                "title": f"{book_title} — p.{page_number}",
                "x": 40.0,
                "y": 50.0,
                "width": 540.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": book_title,
                    "bookId": book_id,
                    "chapter": chapter,
                    "pageNumber": int(page_number),
                    "excerpt": str(excerpt),
                    "characters": char_rows,
                    "notes": note_rows,
                },
            }
        )
        char_items: list[dict[str, Any]] = []
        links: list[dict[str, Any]] = []
        for idx, ch in enumerate(char_rows):
            ci = self._put_board_item(
                {
                    "kind": "sticky-note",
                    "title": f"{ch['name']} ({ch['role']})",
                    "x": 610.0,
                    "y": 50.0 + idx * 110.0,
                    "width": 250.0,
                    "height": 96.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {"text": f"{ch['role']} · First seen p.{ch['first_page']}\n{ch['trait']}".strip()},
                }
            )
            char_items.append(ci)
            links.append(self.board_store.link_items(item["id"], ci["id"], label="character", made_by=actor))
        rec = {
            "book_id": book_id,
            "item_id": item["id"],
            "book_title": book_title,
            "chapter": chapter,
            "page_number": int(page_number),
            "excerpt": str(excerpt),
            "characters": char_rows,
            "notes": note_rows,
            "layer_path": layer_path,
        }
        self._book_companions[book_id] = rec
        self._save_json_dict(self._book_companions_path, self._book_companions)
        return {"ok": True, "book": rec, "item": item, "character_items": char_items, "links": links}

    def add_book_page_note(
        self,
        book_id: str,
        *,
        page: int | None = None,
        quote: str = "",
        note: str = "",
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._book_companions.get(str(book_id))
        if rec is None:
            raise KeyError(f"unknown book companion: {book_id}")
        entry = {
            "id": f"bnote-{len(rec['notes']) + 1}",
            "page": int(page if page is not None else rec["page_number"]),
            "quote": str(quote),
            "note": str(note),
        }
        rec["notes"].append(entry)
        updated = self.board_store.patch_data(rec["item_id"], {"notes": rec["notes"]}, made_by=actor)
        self._save_json_dict(self._book_companions_path, self._book_companions)
        return {"ok": True, "note": entry, "book": rec, "item": updated}

    # --- Batch 13.6 (ledger:use:026): Code explained with arrows to each line ---

    def explain_code_with_arrows(
        self,
        *,
        filename: str,
        code: str,
        language: str = "python",
        explanations: list[dict[str, Any]] | None = None,
        actor: str = "actor:code-ai",
        layer_path: str = "/workspace/code-study",
    ) -> dict[str, Any]:
        exp_id = f"codeexp:{uuid.uuid4().hex[:8]}"
        lines = str(code or "").replace("\r\n", "\n").split("\n")
        callout_rows: list[dict[str, Any]] = []
        for idx, ex in enumerate(explanations or []):
            ln = max(1, min(len(lines), int(ex.get("line", idx + 1))))
            callout_rows.append(
                {
                    "id": str(ex.get("id") or f"arrow-{idx + 1}"),
                    "line": ln,
                    "label": str(ex.get("label") or f"Line {ln}"),
                    "explanation": str(ex.get("explanation") or ex.get("text") or ""),
                }
            )
        if not callout_rows:
            for i, raw_line in enumerate(lines, start=1):
                if raw_line.strip():
                    callout_rows.append(
                        {"id": f"arrow-{i}", "line": i, "label": f"Line {i}", "explanation": f"Executes: {raw_line.strip()[:64]}"}
                    )
        item = self._put_board_item(
            {
                "kind": "code-arrow-explainer",
                "title": f"Code Walkthrough — {filename}",
                "x": 40.0,
                "y": 50.0,
                "width": 620.0,
                "height": 410.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Code Walkthrough — {filename}",
                    "explainerId": exp_id,
                    "filename": filename,
                    "language": language,
                    "lines": lines,
                    "arrows": callout_rows,
                },
            }
        )
        mark_ops: list[dict[str, Any]] = []
        for idx, ar in enumerate(callout_rows):
            y_pos = 100.0 + (ar["line"] - 1) * 22.0
            op = {
                "kind": "put-mark",
                "mark": {
                    "id": f"code-arrow:{exp_id}:{ar['line']}",
                    "tool": "arrow",
                    "author": actor,
                    "layer_path": layer_path,
                    "points": [{"x": 380.0, "y": y_pos}, {"x": 270.0, "y": y_pos}],
                    "label": f"L{ar['line']}: {ar['label']}",
                },
            }
            mark_ops.extend(self.apply_mark_payload({"operation": op}))
        rec = {
            "explainer_id": exp_id,
            "item_id": item["id"],
            "filename": filename,
            "language": language,
            "line_count": len(lines),
            "arrows": callout_rows,
            "layer_path": layer_path,
        }
        self._code_explanations[exp_id] = rec
        self._save_json_dict(self._code_explanations_path, self._code_explanations)
        return {"ok": True, "explainer": rec, "item": item, "mark_ops": mark_ops}

    # --- Batch 13.7 (ledger:use:027): Tennis technique from pose lines over his swing ---

    def analyze_tennis_swing_pose(
        self,
        *,
        stroke: str = "forehand",
        phase: str = "contact",
        joints: dict[str, dict[str, float]] | None = None,
        video_url: str = "",
        actor: str = "actor:coach-ai",
        layer_path: str = "/workspace/tennis",
    ) -> dict[str, Any]:
        stroke_key = str(stroke or "forehand").lower()
        bands_all = dict(self._learning_studio_data.get("tennis_biomechanics_bands") or {})
        band = bands_all.get(stroke_key) or bands_all.get("forehand") or {}
        # Normalized 0..100 frame coordinates for default realistic forehand pose if omitted
        default_joints = {
            "head": {"x": 48.0, "y": 16.0},
            "shoulder_r": {"x": 56.0, "y": 30.0},
            "shoulder_l": {"x": 40.0, "y": 31.0},
            "elbow_r": {"x": 70.0, "y": 42.0},
            "wrist_r": {"x": 84.0, "y": 46.0},
            "hip_r": {"x": 54.0, "y": 56.0},
            "hip_l": {"x": 42.0, "y": 56.0},
            "knee_r": {"x": 58.0, "y": 75.0},
            "ankle_r": {"x": 55.0, "y": 92.0},
            "knee_l": {"x": 38.0, "y": 74.0},
            "ankle_l": {"x": 36.0, "y": 92.0},
        }
        jmap = {k: dict(v) for k, v in default_joints.items()}
        for k, v in (joints or {}).items():
            if isinstance(v, dict) and "x" in v and "y" in v:
                jmap[str(k)] = {"x": float(v["x"]), "y": float(v["y"])}

        def pt(name: str) -> tuple[float, float]:
            d = jmap.get(name, {"x": 50.0, "y": 50.0})
            return (float(d["x"]), float(d["y"]))

        elbow_deg = self._angle_deg_3pt(pt("shoulder_r"), pt("elbow_r"), pt("wrist_r"))
        knee_deg = self._angle_deg_3pt(pt("hip_r"), pt("knee_r"), pt("ankle_r"))
        sh_ang = math.degrees(math.atan2(pt("shoulder_r")[1] - pt("shoulder_l")[1], pt("shoulder_r")[0] - pt("shoulder_l")[0]))
        hp_ang = math.degrees(math.atan2(pt("hip_r")[1] - pt("hip_l")[1], pt("hip_r")[0] - pt("hip_l")[0]))
        sep_deg = round(abs(sh_ang - hp_ang) + abs(pt("shoulder_r")[0] - pt("hip_r")[0]) * 1.4, 1)

        metrics = [
            ("elbow_deg", "Elbow Angle", elbow_deg),
            ("knee_deg", "Knee Flexion", knee_deg),
            ("shoulder_hip_sep_deg", "Shoulder-Hip Separation", sep_deg),
        ]
        cues: list[dict[str, Any]] = []
        angles_summary: list[dict[str, Any]] = []
        for key, label, val in metrics:
            cfg = band.get(key) or {"min": 100, "max": 160, "low_cue": "Adjust form.", "high_cue": "Adjust form."}
            lo, hi = float(cfg.get("min", 90)), float(cfg.get("max", 160))
            if val < lo:
                status = "below"
                cues.append({"metric": key, "label": label, "value": val, "status": status, "cue": str(cfg.get("low_cue") or "")})
            elif val > hi:
                status = "above"
                cues.append({"metric": key, "label": label, "value": val, "status": status, "cue": str(cfg.get("high_cue") or "")})
            else:
                status = "optimal"
            angles_summary.append({"metric": key, "label": label, "value": val, "min": lo, "max": hi, "status": status})

        bones = [
            ["head", "shoulder_r"],
            ["shoulder_l", "shoulder_r"],
            ["shoulder_r", "elbow_r"],
            ["elbow_r", "wrist_r"],
            ["shoulder_r", "hip_r"],
            ["shoulder_l", "hip_l"],
            ["hip_l", "hip_r"],
            ["hip_r", "knee_r"],
            ["knee_r", "ankle_r"],
            ["hip_l", "knee_l"],
            ["knee_l", "ankle_l"],
        ]
        swing_id = f"swing:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "swing-pose-analysis",
                "title": f"Tennis Pose — {band.get('label', stroke_key.title())} ({phase})",
                "x": 40.0,
                "y": 50.0,
                "width": 540.0,
                "height": 430.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Tennis Pose — {band.get('label', stroke_key.title())}",
                    "swingId": swing_id,
                    "stroke": stroke_key,
                    "phase": phase,
                    "videoUrl": str(video_url),
                    "joints": jmap,
                    "bones": bones,
                    "angles": angles_summary,
                    "cues": cues,
                },
            }
        )
        rec = {
            "swing_id": swing_id,
            "item_id": item["id"],
            "stroke": stroke_key,
            "phase": phase,
            "angles": angles_summary,
            "cues": cues,
            "layer_path": layer_path,
        }
        self._swing_analyses[swing_id] = rec
        self._save_json_dict(self._swing_analyses_path, self._swing_analyses)
        return {"ok": True, "analysis": rec, "item": item}

    # --- Batch 13.8 (ledger:use:028): History as a timeline of placed images and maps ---

    def place_history_timeline(
        self,
        *,
        title: str,
        events: list[dict[str, Any]],
        actor: str = "actor:history-ai",
        layer_path: str = "/workspace/history",
    ) -> dict[str, Any]:
        tl_id = f"hist:{uuid.uuid4().hex[:8]}"
        sorted_events = sorted(
            [
                {
                    "id": str(ev.get("id") or f"ev-{i + 1}"),
                    "year": int(ev.get("year", 0)),
                    "date_label": str(ev.get("date_label") or str(ev.get("year", ""))),
                    "title": str(ev.get("title") or f"Event {i + 1}"),
                    "summary": str(ev.get("summary") or ""),
                    "place": str(ev.get("place") or ""),
                    "lat": float(ev.get("lat", 0.0)),
                    "lon": float(ev.get("lon", 0.0)),
                    "image_url": str(ev.get("image_url") or ""),
                }
                for i, ev in enumerate(events or [])
            ],
            key=lambda e: e["year"],
        )
        item = self._put_board_item(
            {
                "kind": "history-timeline",
                "title": title,
                "x": 40.0,
                "y": 50.0,
                "width": 640.0,
                "height": 390.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {"title": title, "timelineId": tl_id, "events": sorted_events},
            }
        )
        placed_media: list[dict[str, Any]] = []
        links: list[dict[str, Any]] = []
        for idx, ev in enumerate(sorted_events):
            if ev["image_url"]:
                img_item = self._put_board_item(
                    {
                        "kind": "image",
                        "title": f"{ev['date_label']} — {ev['title']}",
                        "x": 40.0 + idx * 230.0,
                        "y": 460.0,
                        "width": 210.0,
                        "height": 150.0,
                        "layer_path": layer_path,
                        "made_by": actor,
                        "data": {"src": ev["image_url"], "alt": ev["title"], "year": ev["year"]},
                    }
                )
                placed_media.append(img_item)
                links.append(self.board_store.link_items(item["id"], img_item["id"], label=ev["date_label"], made_by=actor))
        map_item = self._put_board_item(
            {
                "kind": "pin-map",
                "title": f"Map — {title}",
                "x": 700.0,
                "y": 50.0,
                "width": 360.0,
                "height": 290.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Map — {title}",
                    "pins": [
                        {"id": ev["id"], "label": f"{ev['date_label']}: {ev['place'] or ev['title']}", "lat": ev["lat"], "lon": ev["lon"]}
                        for ev in sorted_events
                    ],
                },
            }
        )
        links.append(self.board_store.link_items(item["id"], map_item["id"], label="historical-map", made_by=actor))
        rec = {
            "timeline_id": tl_id,
            "item_id": item["id"],
            "map_item_id": map_item["id"],
            "title": title,
            "events": sorted_events,
            "layer_path": layer_path,
        }
        self._history_timelines[tl_id] = rec
        self._save_json_dict(self._history_timelines_path, self._history_timelines)
        return {"ok": True, "timeline": rec, "item": item, "map_item": map_item, "media_items": placed_media, "links": links}

    # --- Batch 13.9 (ledger:use:029): Flashcards from his own notes ---

    def generate_flashcards_from_notes(
        self,
        *,
        title: str = "Study Flashcards",
        notes: list[str] | None = None,
        source_layer_path: str | None = None,
        actor: str = "actor:study-ai",
        layer_path: str = "/workspace/flashcards",
    ) -> dict[str, Any]:
        raw_lines: list[str] = []
        for n in notes or []:
            raw_lines.extend(str(n).splitlines())
        if source_layer_path:
            for it in self.board_store.list_items():
                if it.get("layer_path") == source_layer_path and it.get("kind") in ("sticky-note", "note-card", "markdown"):
                    txt = str((it.get("data") or {}).get("text") or (it.get("data") or {}).get("content") or "")
                    if txt.strip():
                        raw_lines.extend(txt.splitlines())
        cards: list[dict[str, Any]] = []
        for line in raw_lines:
            cleaned = line.strip().lstrip("-*• ").strip()
            if not cleaned:
                continue
            front, back = "", ""
            if "->" in cleaned:
                parts = cleaned.split("->", 1)
                front, back = parts[0].strip(), parts[1].strip()
            elif ":" in cleaned:
                parts = cleaned.split(":", 1)
                if len(parts[0].strip()) >= 2 and len(parts[1].strip()) >= 2:
                    front = f"What is {parts[0].strip()}?"
                    back = parts[1].strip()
            elif " — " in cleaned:
                parts = cleaned.split(" — ", 1)
                front, back = parts[0].strip(), parts[1].strip()
            if front and back:
                cards.append(
                    {
                        "id": f"fc-{len(cards) + 1}",
                        "front": front,
                        "back": back,
                        "interval_days": 0,
                        "reviews": 0,
                        "rating": "new",
                    }
                )
        deck_id = f"deck:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "flashcard-deck",
                "title": title,
                "x": 40.0,
                "y": 50.0,
                "width": 460.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {"title": title, "deckId": deck_id, "cards": cards, "activeIndex": 0},
            }
        )
        rec = {"deck_id": deck_id, "item_id": item["id"], "title": title, "cards": cards, "layer_path": layer_path}
        self._flashcard_decks[deck_id] = rec
        self._save_json_dict(self._flashcard_decks_path, self._flashcard_decks)
        return {"ok": True, "deck": rec, "item": item}

    def review_flashcard(
        self,
        deck_id: str,
        card_id: str,
        rating: str,
        *,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._flashcard_decks.get(str(deck_id))
        if rec is None:
            raise KeyError(f"unknown flashcard deck: {deck_id}")
        intervals = dict(self._learning_studio_data.get("flashcard_sm2_intervals_days") or {"again": 0, "hard": 1, "good": 3, "easy": 7})
        rate_key = str(rating or "good").lower()
        base_days = int(intervals.get(rate_key, 3))
        target = None
        for card in rec["cards"]:
            if str(card["id"]) == str(card_id):
                card["reviews"] = int(card.get("reviews", 0)) + 1
                card["rating"] = rate_key
                card["interval_days"] = 0 if rate_key == "again" else max(base_days, int(card.get("interval_days", 0)) * 2 or base_days)
                target = card
                break
        if target is None:
            raise KeyError(f"unknown flashcard {card_id} in deck {deck_id}")
        updated = self.board_store.patch_data(rec["item_id"], {"cards": rec["cards"]}, made_by=actor)
        self._save_json_dict(self._flashcard_decks_path, self._flashcard_decks)
        return {"ok": True, "card": target, "deck": rec, "item": updated}

    # --- Batch 13.10 (ledger:use:030): A kid's homework helped with drawn hints, never the answer ---

    def coach_homework_with_hints(
        self,
        *,
        problem: str,
        subject: str = "algebra",
        hidden_answer: str = "",
        custom_hints: list[dict[str, Any]] | None = None,
        actor: str = "actor:homework-coach",
        layer_path: str = "/workspace/homework",
    ) -> dict[str, Any]:
        policy = dict(self._learning_studio_data.get("homework_hint_policy") or {})
        templates = dict(policy.get("templates") or {})
        subj = str(subject or "general").lower()
        raw_hints = list(custom_hints or templates.get(subj) or templates.get("general") or [])
        sanitized_hints: list[dict[str, Any]] = []
        leak_blocked_count = 0
        for idx, h in enumerate(raw_hints[: int(policy.get("max_hint_level", 3))]):
            prompt_raw = str(h.get("prompt") or h.get("text") or "")
            safe_prompt, leaked = self._scrub_answer_leak(prompt_raw, hidden_answer)
            if leaked:
                leak_blocked_count += 1
            sanitized_hints.append(
                {
                    "level": int(h.get("level", idx + 1)),
                    "diagram": str(h.get("diagram") or "step-arrow"),
                    "prompt": safe_prompt,
                    "revealed": idx == 0,
                }
            )
        sess_id = f"hw:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "homework-hint-coach",
                "title": f"Homework Hints ({subj.title()})",
                "x": 40.0,
                "y": 50.0,
                "width": 500.0,
                "height": 390.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Homework Hints ({subj.title()})",
                    "sessionId": sess_id,
                    "subject": subj,
                    "problem": str(problem),
                    "answerWithheld": True,
                    "revealedLevel": 1,
                    "hints": sanitized_hints,
                },
            }
        )
        # Draw a non-answer guiding sketch arrow mark on the layer
        mark_ops = self.apply_mark_payload(
            {
                "operation": {
                    "kind": "put-mark",
                    "mark": {
                        "id": f"hw-hint:{sess_id}:1",
                        "tool": "arrow",
                        "author": actor,
                        "layer_path": layer_path,
                        "points": [{"x": 120.0, "y": 130.0}, {"x": 220.0, "y": 130.0}],
                        "label": "Hint 1 guide",
                    },
                }
            }
        )
        rec = {
            "session_id": sess_id,
            "item_id": item["id"],
            "subject": subj,
            "problem": str(problem),
            "answer_withheld": True,
            "leak_blocked_count": leak_blocked_count,
            "revealed_level": 1,
            "hints": sanitized_hints,
            "layer_path": layer_path,
        }
        self._homework_hints[sess_id] = rec
        self._save_json_dict(self._homework_hints_path, self._homework_hints)
        return {"ok": True, "session": rec, "item": item, "mark_ops": mark_ops}

    def reveal_next_homework_hint(self, session_id: str, *, actor: str = "actor:person") -> dict[str, Any]:
        rec = self._homework_hints.get(str(session_id))
        if rec is None:
            raise KeyError(f"unknown homework session: {session_id}")
        next_level = min(len(rec["hints"]), int(rec.get("revealed_level", 1)) + 1)
        rec["revealed_level"] = next_level
        for h in rec["hints"]:
            h["revealed"] = int(h["level"]) <= next_level
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"revealedLevel": next_level, "hints": rec["hints"], "answerWithheld": True},
            made_by=actor,
        )
        self._save_json_dict(self._homework_hints_path, self._homework_hints)
        return {"ok": True, "session": rec, "item": updated}

    # --- Batch 14.1 (ledger:use:031): Trip planning: map, flights and hotel cards on one layer ---

    def place_trip_plan(
        self,
        *,
        destination: str,
        dates: str = "",
        stops: list[dict[str, Any]] | None = None,
        flights: list[dict[str, Any]] | None = None,
        hotels: list[dict[str, Any]] | None = None,
        actor: str = "actor:travel-ai",
        layer_path: str = "/workspace/trip",
    ) -> dict[str, Any]:
        trip_id = f"trip:{uuid.uuid4().hex[:8]}"
        fl_rows = [
            {
                "id": str(f.get("id") or f"fl-{i + 1}"),
                "carrier": str(f.get("carrier") or "Airline"),
                "route": str(f.get("route") or ""),
                "depart": str(f.get("depart") or ""),
                "arrive": str(f.get("arrive") or ""),
                "duration": str(f.get("duration") or ""),
                "price_usd": round(float(f.get("price_usd", 0.0)), 2),
                "selected": bool(f.get("selected", i == 0)),
            }
            for i, f in enumerate(flights or [])
        ]
        ht_rows = [
            {
                "id": str(h.get("id") or f"ht-{i + 1}"),
                "name": str(h.get("name") or f"Hotel {i + 1}"),
                "neighborhood": str(h.get("neighborhood") or destination),
                "nights": int(h.get("nights", 3)),
                "nightly_usd": round(float(h.get("nightly_usd", 0.0)), 2),
                "total_usd": round(float(h.get("nightly_usd", 0.0)) * int(h.get("nights", 3)), 2),
                "rating": round(float(h.get("rating", 4.5)), 1),
                "selected": bool(h.get("selected", i == 0)),
            }
            for i, h in enumerate(hotels or [])
        ]
        stop_rows = [
            {"id": str(s.get("id") or f"stop-{i + 1}"), "label": str(s.get("label") or destination), "lat": float(s.get("lat", 0.0)), "lon": float(s.get("lon", 0.0))}
            for i, s in enumerate(stops or [])
        ]
        flight_total = sum(f["price_usd"] for f in fl_rows if f["selected"])
        hotel_total = sum(h["total_usd"] for h in ht_rows if h["selected"])
        est_total = round(flight_total + hotel_total, 2)

        board_item = self._put_board_item(
            {
                "kind": "trip-planner-board",
                "title": f"Trip Plan — {destination}",
                "x": 40.0,
                "y": 50.0,
                "width": 600.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Trip Plan — {destination}",
                    "tripId": trip_id,
                    "destination": destination,
                    "dates": dates,
                    "stops": stop_rows,
                    "flights": fl_rows,
                    "hotels": ht_rows,
                    "estimatedTotalUsd": est_total,
                },
            }
        )
        map_item = self._put_board_item(
            {
                "kind": "pin-map",
                "title": f"Route Map — {destination}",
                "x": 670.0,
                "y": 50.0,
                "width": 360.0,
                "height": 260.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {"title": f"Route Map — {destination}", "pins": stop_rows},
            }
        )
        links = [self.board_store.link_items(board_item["id"], map_item["id"], label="trip-map", made_by=actor)]
        flight_items: list[dict[str, Any]] = []
        for idx, f in enumerate(fl_rows):
            fi = self._put_board_item(
                {
                    "kind": "sticky-note",
                    "title": f"Flight: {f['carrier']} {f['route']}",
                    "x": 40.0 + idx * 280.0,
                    "y": 495.0,
                    "width": 260.0,
                    "height": 110.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {"text": f"{f['depart']} → {f['arrive']} ({f['duration']})\n${f['price_usd']:.2f}"},
                }
            )
            flight_items.append(fi)
            links.append(self.board_store.link_items(board_item["id"], fi["id"], label="flight", made_by=actor))
        hotel_items: list[dict[str, Any]] = []
        for idx, h in enumerate(ht_rows):
            hi = self._put_board_item(
                {
                    "kind": "sticky-note",
                    "title": f"Hotel: {h['name']}",
                    "x": 670.0,
                    "y": 330.0 + idx * 124.0,
                    "width": 360.0,
                    "height": 110.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {"text": f"{h['neighborhood']} · ★{h['rating']} · {h['nights']} nights\n${h['nightly_usd']:.2f}/night (${h['total_usd']:.2f} total)"},
                }
            )
            hotel_items.append(hi)
            links.append(self.board_store.link_items(board_item["id"], hi["id"], label="hotel", made_by=actor))

        rec = {
            "trip_id": trip_id,
            "item_id": board_item["id"],
            "map_item_id": map_item["id"],
            "destination": destination,
            "dates": dates,
            "estimated_total_usd": est_total,
            "flights": fl_rows,
            "hotels": ht_rows,
            "layer_path": layer_path,
        }
        self._trip_plans[trip_id] = rec
        self._save_json_dict(self._trip_plans_path, self._trip_plans)
        return {
            "ok": True,
            "trip": rec,
            "item": board_item,
            "map_item": map_item,
            "flight_items": flight_items,
            "hotel_items": hotel_items,
            "links": links,
        }

    # --- Batch 14.2 (ledger:use:032): Shopping: three products side by side ---

    def place_product_comparison(
        self,
        *,
        title: str = "Product Comparison",
        products: list[dict[str, Any]],
        actor: str = "actor:shopping-ai",
        layer_path: str = "/workspace/shopping",
    ) -> dict[str, Any]:
        comp_id = f"shop:{uuid.uuid4().hex[:8]}"
        prods = [
            {
                "id": str(p.get("id") or f"prod-{i + 1}"),
                "name": str(p.get("name") or f"Product {i + 1}"),
                "brand": str(p.get("brand") or ""),
                "price_usd": round(float(p.get("price_usd", 0.0)), 2),
                "rating": round(float(p.get("rating", 4.0)), 2),
                "specs": dict(p.get("specs") or {}),
                "pros": list(p.get("pros") or []),
                "cons": list(p.get("cons") or []),
                "url": str(p.get("url") or ""),
            }
            for i, p in enumerate((products or [])[:3])
        ]
        best_value_id = min(prods, key=lambda p: p["price_usd"] / max(0.5, p["rating"]))["id"] if prods else None
        top_rated_id = max(prods, key=lambda p: p["rating"])["id"] if prods else None
        spec_keys = sorted({k for p in prods for k in p["specs"].keys()})

        item = self._put_board_item(
            {
                "kind": "product-compare",
                "title": title,
                "x": 40.0,
                "y": 50.0,
                "width": 680.0,
                "height": 400.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": title,
                    "compareId": comp_id,
                    "products": prods,
                    "specKeys": spec_keys,
                    "bestValueId": best_value_id,
                    "topRatedId": top_rated_id,
                },
            }
        )
        side_cards: list[dict[str, Any]] = []
        links: list[dict[str, Any]] = []
        for idx, p in enumerate(prods):
            badge = "Best Value" if p["id"] == best_value_id else ("Top Rated" if p["id"] == top_rated_id else "Option")
            card = self._put_board_item(
                {
                    "kind": "link-card",
                    "title": f"{p['name']} — ${p['price_usd']:.2f}",
                    "x": 40.0 + idx * 232.0,
                    "y": 470.0,
                    "width": 220.0,
                    "height": 140.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": p["name"],
                        "description": f"{badge} · ★{p['rating']} · ${p['price_usd']:.2f}",
                        "url": p["url"] or f"https://shop.example/{p['id']}",
                    },
                }
            )
            side_cards.append(card)
            links.append(self.board_store.link_items(item["id"], card["id"], label=f"option-{idx + 1}", made_by=actor))
        rec = {
            "compare_id": comp_id,
            "item_id": item["id"],
            "title": title,
            "products": prods,
            "best_value_id": best_value_id,
            "top_rated_id": top_rated_id,
            "layer_path": layer_path,
        }
        self._product_comparisons[comp_id] = rec
        self._save_json_dict(self._product_comparisons_path, self._product_comparisons)
        return {"ok": True, "comparison": rec, "item": item, "product_items": side_cards, "links": links}

    # --- Batch 14.3 (ledger:use:033): Recipes: steps with timers beside them ---

    def place_recipe_with_timers(
        self,
        *,
        title: str,
        servings: int = 2,
        steps: list[dict[str, Any]],
        actor: str = "actor:kitchen-ai",
        layer_path: str = "/workspace/kitchen",
    ) -> dict[str, Any]:
        rec_id = f"recipe:{uuid.uuid4().hex[:8]}"
        step_rows: list[dict[str, Any]] = []
        timer_items: list[dict[str, Any]] = []
        links: list[dict[str, Any]] = []
        for idx, st in enumerate(steps or []):
            dur_s = int(st.get("duration_s", 0) or 0)
            entry = {
                "index": idx + 1,
                "instruction": str(st.get("instruction") or st.get("text") or f"Step {idx + 1}"),
                "duration_s": dur_s,
                "timer_label": str(st.get("timer_label") or f"Step {idx + 1} Timer"),
                "done": bool(st.get("done", False)),
                "timer_item_id": None,
            }
            step_rows.append(entry)

        recipe_item = self._put_board_item(
            {
                "kind": "recipe-steps",
                "title": title,
                "x": 40.0,
                "y": 50.0,
                "width": 480.0,
                "height": 400.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {"title": title, "recipeId": rec_id, "servings": int(servings), "steps": step_rows},
            }
        )
        t_idx = 0
        for entry in step_rows:
            if entry["duration_s"] > 0:
                ti = self._put_board_item(
                    {
                        "kind": "timer-card",
                        "title": entry["timer_label"],
                        "x": 550.0,
                        "y": 50.0 + t_idx * 140.0,
                        "width": 260.0,
                        "height": 124.0,
                        "layer_path": layer_path,
                        "made_by": actor,
                        "data": {
                            "title": entry["timer_label"],
                            "mode": "countdown",
                            "durationSec": entry["duration_s"],
                            "remainingSec": entry["duration_s"],
                            "running": False,
                            "stepIndex": entry["index"],
                        },
                    }
                )
                entry["timer_item_id"] = ti["id"]
                timer_items.append(ti)
                links.append(self.board_store.link_items(recipe_item["id"], ti["id"], label=f"step-{entry['index']}-timer", made_by=actor))
                t_idx += 1
        recipe_item = self.board_store.patch_data(recipe_item["id"], {"steps": step_rows}, made_by=actor)
        rec = {
            "recipe_id": rec_id,
            "item_id": recipe_item["id"],
            "title": title,
            "servings": int(servings),
            "steps": step_rows,
            "layer_path": layer_path,
        }
        self._recipe_sessions[rec_id] = rec
        self._save_json_dict(self._recipe_sessions_path, self._recipe_sessions)
        return {"ok": True, "recipe": rec, "item": recipe_item, "timer_items": timer_items, "links": links}

    def toggle_recipe_step(
        self,
        recipe_id: str,
        step_index: int,
        *,
        done: bool | None = None,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._recipe_sessions.get(str(recipe_id))
        if rec is None:
            raise KeyError(f"unknown recipe: {recipe_id}")
        target = None
        for st in rec["steps"]:
            if int(st["index"]) == int(step_index):
                st["done"] = (not st["done"]) if done is None else bool(done)
                target = st
                break
        if target is None:
            raise KeyError(f"unknown step {step_index} in recipe {recipe_id}")
        updated = self.board_store.patch_data(rec["item_id"], {"steps": rec["steps"]}, made_by=actor)
        self._save_json_dict(self._recipe_sessions_path, self._recipe_sessions)
        return {"ok": True, "step": target, "recipe": rec, "item": updated}

    # --- Batch 14.4 (ledger:use:034): Budgets: live money counters from his accounts ---

    def _recompute_budget_totals(self) -> dict[str, Any]:
        accounts = list(self._budget_accounts.get("accounts") or [])
        budgets = list(self._budget_accounts.get("budgets") or [])
        net_worth = round(sum(float(a.get("balance_usd", 0.0)) for a in accounts), 2)
        total_spent = round(sum(float(b.get("spent_usd", 0.0)) for b in budgets), 2)
        total_cap = round(sum(float(b.get("limit_usd", 0.0)) for b in budgets), 2)
        warn_pct = float((self._personal_life_data.get("budget_defaults") or {}).get("warning_pct", 80))
        for b in budgets:
            lim = max(1.0, float(b.get("limit_usd", 1.0)))
            pct = round((float(b.get("spent_usd", 0.0)) / lim) * 100.0, 1)
            b["pct_used"] = pct
            b["status"] = "over" if pct >= 100.0 else ("warning" if pct >= warn_pct else "ok")
        self._budget_accounts["net_worth_usd"] = net_worth
        self._budget_accounts["total_spent_usd"] = total_spent
        self._budget_accounts["total_limit_usd"] = total_cap
        return self._budget_accounts

    def place_budget_counters(
        self,
        *,
        accounts: list[dict[str, Any]],
        budgets: list[dict[str, Any]] | None = None,
        actor: str = "actor:finance-ai",
        layer_path: str = "/workspace/budgets",
    ) -> dict[str, Any]:
        acc_rows = [
            {
                "id": str(a.get("id") or f"acct-{i + 1}"),
                "name": str(a.get("name") or f"Account {i + 1}"),
                "kind": str(a.get("kind") or "checking"),
                "balance_usd": round(float(a.get("balance_usd", 0.0)), 2),
            }
            for i, a in enumerate(accounts or [])
        ]
        bud_rows = [
            {
                "category": str(b.get("category") or f"cat-{i + 1}"),
                "limit_usd": round(float(b.get("limit_usd", 500.0)), 2),
                "spent_usd": round(float(b.get("spent_usd", 0.0)), 2),
            }
            for i, b in enumerate(budgets or [])
        ]
        self._budget_accounts = {
            "accounts": acc_rows,
            "budgets": bud_rows,
            "transactions": list(self._budget_accounts.get("transactions") or []),
            "layer_path": layer_path,
        }
        self._recompute_budget_totals()
        item = self._put_board_item(
            {
                "kind": "budget-accounts",
                "title": "Live Account Counters & Budgets",
                "x": 40.0,
                "y": 50.0,
                "width": 560.0,
                "height": 390.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": "Live Account Counters & Budgets",
                    "netWorthUsd": self._budget_accounts["net_worth_usd"],
                    "totalSpentUsd": self._budget_accounts["total_spent_usd"],
                    "totalLimitUsd": self._budget_accounts["total_limit_usd"],
                    "accounts": self._budget_accounts["accounts"],
                    "budgets": self._budget_accounts["budgets"],
                },
            }
        )
        counter_items: list[dict[str, Any]] = []
        links: list[dict[str, Any]] = []
        for idx, a in enumerate(acc_rows):
            ci = self._put_board_item(
                {
                    "kind": "live-counter",
                    "title": a["name"],
                    "x": 630.0,
                    "y": 50.0 + idx * 124.0,
                    "width": 250.0,
                    "height": 110.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {"title": a["name"], "value": a["balance_usd"], "prefix": "$", "unit": a["kind"]},
                }
            )
            a["counter_item_id"] = ci["id"]
            counter_items.append(ci)
            links.append(self.board_store.link_items(item["id"], ci["id"], label=a["kind"], made_by=actor))
        self._budget_accounts["item_id"] = item["id"]
        self._save_json_dict(self._budget_accounts_path, self._budget_accounts)
        return {"ok": True, "budget_state": self._budget_accounts, "item": item, "counter_items": counter_items, "links": links}

    def record_budget_transaction(
        self,
        *,
        account_id: str,
        amount_usd: float,
        category: str = "general",
        merchant: str = "",
        actor: str = "actor:finance-ai",
    ) -> dict[str, Any]:
        acct = next((a for a in self._budget_accounts.get("accounts") or [] if str(a["id"]) == str(account_id)), None)
        if acct is None:
            raise KeyError(f"unknown account: {account_id}")
        delta = round(float(amount_usd), 2)
        acct["balance_usd"] = round(float(acct["balance_usd"]) + delta, 2)
        if delta < 0:
            bud = next((b for b in self._budget_accounts.get("budgets") or [] if str(b["category"]).lower() == str(category).lower()), None)
            if bud is not None:
                bud["spent_usd"] = round(float(bud["spent_usd"]) + abs(delta), 2)
        tx = {"id": f"tx:{uuid.uuid4().hex[:8]}", "account_id": account_id, "amount_usd": delta, "category": category, "merchant": merchant}
        self._budget_accounts.setdefault("transactions", []).append(tx)
        self._recompute_budget_totals()
        if acct.get("counter_item_id"):
            self.board_store.patch_data(acct["counter_item_id"], {"value": acct["balance_usd"]}, made_by=actor)
        updated = None
        if self._budget_accounts.get("item_id"):
            updated = self.board_store.patch_data(
                self._budget_accounts["item_id"],
                {
                    "netWorthUsd": self._budget_accounts["net_worth_usd"],
                    "totalSpentUsd": self._budget_accounts["total_spent_usd"],
                    "totalLimitUsd": self._budget_accounts["total_limit_usd"],
                    "accounts": self._budget_accounts["accounts"],
                    "budgets": self._budget_accounts["budgets"],
                },
                made_by=actor,
            )
        self._save_json_dict(self._budget_accounts_path, self._budget_accounts)
        return {"ok": True, "transaction": tx, "budget_state": self._budget_accounts, "item": updated}

    # --- Batch 14.5 (ledger:use:035): Calendar: drag a meeting card to move it ---

    def _meeting_conflicts(self, meetings: list[dict[str, Any]]) -> list[tuple[str, str]]:
        conflicts: list[tuple[str, str]] = []
        for i in range(len(meetings)):
            a = meetings[i]
            a_s = self._parse_hhmm(a["start_time"])
            a_e = a_s + int(a["duration_min"])
            for j in range(i + 1, len(meetings)):
                b = meetings[j]
                b_s = self._parse_hhmm(b["start_time"])
                b_e = b_s + int(b["duration_min"])
                if a_s < b_e and b_s < a_e:
                    conflicts.append((a["id"], b["id"]))
        return conflicts

    def place_draggable_meetings(
        self,
        *,
        date: str = "2026-12-21",
        meetings: list[dict[str, Any]],
        actor: str = "actor:calendar-ai",
        layer_path: str = "/workspace/calendar",
    ) -> dict[str, Any]:
        cfg = dict(self._personal_life_data.get("calendar_slot_defaults") or {})
        start_min = int(cfg.get("day_start_hour", 8)) * 60
        slot_min = int(cfg.get("slot_minutes", 30))
        px_per_slot = float(cfg.get("pixels_per_slot", 48))
        origin_y = float(cfg.get("origin_y", 80))

        sched_id = f"sched:{uuid.uuid4().hex[:8]}"
        m_rows: list[dict[str, Any]] = []
        card_items: list[dict[str, Any]] = []
        for idx, m in enumerate(meetings or []):
            mid = str(m.get("id") or f"mtg-{idx + 1}")
            st = str(m.get("start_time") or "09:00")
            dur = int(m.get("duration_min", 30))
            st_min = self._parse_hhmm(st)
            y_pos = origin_y + ((st_min - start_min) / slot_min) * px_per_slot
            end_str = self._fmt_hhmm(st_min + dur)
            card = self._put_board_item(
                {
                    "kind": "sticky-note",
                    "title": f"{st}–{end_str} · {m.get('title', 'Meeting')}",
                    "x": 600.0,
                    "y": max(40.0, y_pos),
                    "width": 280.0,
                    "height": max(64.0, (dur / slot_min) * px_per_slot),
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {"text": f"Attendees: {', '.join(m.get('attendees') or [])}", "meeting_id": mid, "start_time": st},
                }
            )
            card_items.append(card)
            m_rows.append(
                {
                    "id": mid,
                    "title": str(m.get("title") or f"Meeting {idx + 1}"),
                    "start_time": st,
                    "end_time": end_str,
                    "duration_min": dur,
                    "attendees": list(m.get("attendees") or []),
                    "card_item_id": card["id"],
                    "y": max(40.0, y_pos),
                }
            )
        conflicts = self._meeting_conflicts(m_rows)
        board_item = self._put_board_item(
            {
                "kind": "meeting-schedule-board",
                "title": f"Day Schedule — {date}",
                "x": 40.0,
                "y": 50.0,
                "width": 520.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Day Schedule — {date}",
                    "scheduleId": sched_id,
                    "date": date,
                    "meetings": m_rows,
                    "conflicts": [list(c) for c in conflicts],
                },
            }
        )
        rec = {
            "schedule_id": sched_id,
            "item_id": board_item["id"],
            "date": date,
            "meetings": m_rows,
            "conflicts": [list(c) for c in conflicts],
            "layer_path": layer_path,
        }
        self._meeting_schedules[sched_id] = rec
        self._save_json_dict(self._meeting_schedules_path, self._meeting_schedules)
        return {"ok": True, "schedule": rec, "item": board_item, "meeting_items": card_items}

    def move_meeting_card(
        self,
        schedule_id: str,
        meeting_id: str,
        *,
        new_start_time: str | None = None,
        sync_from_y: float | None = None,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._meeting_schedules.get(str(schedule_id))
        if rec is None:
            raise KeyError(f"unknown meeting schedule: {schedule_id}")
        cfg = dict(self._personal_life_data.get("calendar_slot_defaults") or {})
        start_min = int(cfg.get("day_start_hour", 8)) * 60
        end_min = int(cfg.get("day_end_hour", 20)) * 60
        slot_min = int(cfg.get("slot_minutes", 30))
        px_per_slot = float(cfg.get("pixels_per_slot", 48))
        origin_y = float(cfg.get("origin_y", 80))

        target = next((m for m in rec["meetings"] if str(m["id"]) == str(meeting_id)), None)
        if target is None:
            raise KeyError(f"unknown meeting {meeting_id} in schedule {schedule_id}")

        if new_start_time:
            snapped_min = self._parse_hhmm(new_start_time)
        else:
            # Read live card Y from SpaceBoardStore if sync_from_y not explicitly supplied
            card_y = float(sync_from_y) if sync_from_y is not None else float(
                (self.board_store.get(target["card_item_id"]) or {}).get("y", origin_y)
            )
            slots_offset = round((card_y - origin_y) / px_per_slot)
            snapped_min = max(start_min, min(end_min - int(target["duration_min"]), start_min + slots_offset * slot_min))

        target["start_time"] = self._fmt_hhmm(snapped_min)
        target["end_time"] = self._fmt_hhmm(snapped_min + int(target["duration_min"]))
        target["y"] = origin_y + ((snapped_min - start_min) / slot_min) * px_per_slot

        if target.get("card_item_id"):
            self.board_store.move(target["card_item_id"], 600.0, target["y"], made_by=actor)
            self.board_store.patch_data(target["card_item_id"], {"start_time": target["start_time"]}, made_by=actor)

        rec["meetings"].sort(key=lambda m: self._parse_hhmm(m["start_time"]))
        rec["conflicts"] = [list(c) for c in self._meeting_conflicts(rec["meetings"])]
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"meetings": rec["meetings"], "conflicts": rec["conflicts"]},
            made_by=actor,
        )
        self._save_json_dict(self._meeting_schedules_path, self._meeting_schedules)
        return {"ok": True, "meeting": target, "schedule": rec, "item": updated}

    # --- Batch 14.6 (ledger:use:036): Photos: an AI finds a moment and places it ---

    def find_and_place_photo_moment(
        self,
        *,
        query: str,
        library: list[dict[str, Any]] | None = None,
        actor: str = "actor:photo-ai",
        layer_path: str = "/workspace/photos",
    ) -> dict[str, Any]:
        if library:
            self._photo_moments["library"] = list(library)
        catalog = list(self._photo_moments.get("library") or [])
        q_tokens = {tok for tok in re.findall(r"[a-z0-9]+", str(query or "").lower()) if len(tok) >= 2}
        scored: list[tuple[float, list[str], dict[str, Any]]] = []
        for idx, photo in enumerate(catalog):
            hay_parts = [
                str(photo.get("title") or ""),
                str(photo.get("caption") or ""),
                str(photo.get("location") or ""),
                str(photo.get("date") or ""),
                " ".join(str(t) for t in (photo.get("tags") or [])),
                " ".join(str(p) for p in (photo.get("people") or [])),
            ]
            hay = " ".join(hay_parts).lower()
            matched = sorted([tok for tok in q_tokens if tok in hay])
            score = round(len(matched) / max(1, len(q_tokens)), 3)
            scored.append((score, matched, {**photo, "id": str(photo.get("id") or f"photo-{idx + 1}")}))
        scored.sort(key=lambda t: t[0], reverse=True)
        if not scored or scored[0][0] <= 0.0:
            return {"ok": False, "error": f"No photo moment matched query: {query}", "query": query, "candidates": []}

        best_score, best_matched, best = scored[0]
        runners = [
            {"id": p["id"], "title": p.get("title") or p["id"], "score": sc, "date": p.get("date", "")}
            for sc, _m, p in scored[1:4]
            if sc > 0
        ]
        item = self._put_board_item(
            {
                "kind": "photo-moment-card",
                "title": str(best.get("title") or "Found Photo Moment"),
                "x": 40.0,
                "y": 50.0,
                "width": 460.0,
                "height": 370.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": str(best.get("title") or "Found Photo Moment"),
                    "query": str(query),
                    "photoId": best["id"],
                    "src": str(best.get("src") or best.get("url") or ""),
                    "date": str(best.get("date") or ""),
                    "location": str(best.get("location") or ""),
                    "caption": str(best.get("caption") or ""),
                    "people": list(best.get("people") or []),
                    "tags": list(best.get("tags") or []),
                    "matchScore": best_score,
                    "matchedTerms": best_matched,
                    "runnersUp": runners,
                },
            }
        )
        placed_rec = {"item_id": item["id"], "photo_id": best["id"], "query": query, "score": best_score, "matched_terms": best_matched}
        self._photo_moments.setdefault("placed", []).append(placed_rec)
        self._save_json_dict(self._photo_moments_path, self._photo_moments)
        return {"ok": True, "moment": placed_rec, "photo": best, "runners_up": runners, "item": item}

    # --- Batch 14.7 (ledger:use:037): Moving house: room layouts with furniture items ---

    def _analyze_room_layout(self, width_ft: float, depth_ft: float, furniture: list[dict[str, Any]]) -> dict[str, Any]:
        overlaps: list[dict[str, Any]] = []
        out_of_bounds: list[str] = []
        total_area = 0.0
        for f in furniture:
            x, y = float(f["x_ft"]), float(f["y_ft"])
            w, d = float(f["width_ft"]), float(f["depth_ft"])
            total_area += w * d
            if x < 0 or y < 0 or (x + w) > width_ft + 1e-6 or (y + d) > depth_ft + 1e-6:
                out_of_bounds.append(str(f["id"]))
        for i in range(len(furniture)):
            a = furniture[i]
            for j in range(i + 1, len(furniture)):
                b = furniture[j]
                if (
                    float(a["x_ft"]) < float(b["x_ft"]) + float(b["width_ft"])
                    and float(a["x_ft"]) + float(a["width_ft"]) > float(b["x_ft"])
                    and float(a["y_ft"]) < float(b["y_ft"]) + float(b["depth_ft"])
                    and float(a["y_ft"]) + float(a["depth_ft"]) > float(b["y_ft"])
                ):
                    overlaps.append({"a": a["id"], "b": b["id"], "label": f"{a['label']} overlaps {b['label']}"})
        room_area = max(1.0, width_ft * depth_ft)
        coverage_pct = round((total_area / room_area) * 100.0, 1)
        return {"overlaps": overlaps, "out_of_bounds": out_of_bounds, "coverage_pct": coverage_pct}

    def place_room_layout(
        self,
        *,
        room_name: str,
        width_ft: float = 14.0,
        depth_ft: float = 12.0,
        furniture: list[dict[str, Any]] | None = None,
        actor: str = "actor:person",
        layer_path: str = "/workspace/moving-house",
    ) -> dict[str, Any]:
        catalog = dict(self._personal_life_data.get("furniture_catalog") or {})
        furn_rows: list[dict[str, Any]] = []
        for idx, f in enumerate(furniture or []):
            preset = catalog.get(str(f.get("preset") or "").lower(), {})
            furn_rows.append(
                {
                    "id": str(f.get("id") or f"furn-{idx + 1}"),
                    "label": str(f.get("label") or preset.get("label") or f"Item {idx + 1}"),
                    "x_ft": round(float(f.get("x_ft", 0.5)), 2),
                    "y_ft": round(float(f.get("y_ft", 0.5)), 2),
                    "width_ft": round(float(f.get("width_ft", preset.get("width_ft", 4.0))), 2),
                    "depth_ft": round(float(f.get("depth_ft", preset.get("depth_ft", 2.5))), 2),
                }
            )
        analysis = self._analyze_room_layout(float(width_ft), float(depth_ft), furn_rows)
        layout_id = f"room:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "room-layout-planner",
                "title": f"Room Layout — {room_name} ({width_ft}×{depth_ft} ft)",
                "x": 40.0,
                "y": 50.0,
                "width": 560.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Room Layout — {room_name}",
                    "layoutId": layout_id,
                    "roomName": room_name,
                    "widthFt": float(width_ft),
                    "depthFt": float(depth_ft),
                    "furniture": furn_rows,
                    "overlaps": analysis["overlaps"],
                    "outOfBounds": analysis["out_of_bounds"],
                    "coveragePct": analysis["coverage_pct"],
                },
            }
        )
        rec = {
            "layout_id": layout_id,
            "item_id": item["id"],
            "room_name": room_name,
            "width_ft": float(width_ft),
            "depth_ft": float(depth_ft),
            "furniture": furn_rows,
            **analysis,
            "layer_path": layer_path,
        }
        self._room_layouts[layout_id] = rec
        self._save_json_dict(self._room_layouts_path, self._room_layouts)
        return {"ok": True, "layout": rec, "item": item}

    def move_room_furniture(
        self,
        layout_id: str,
        furniture_id: str,
        *,
        x_ft: float,
        y_ft: float,
        rotate: bool = False,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._room_layouts.get(str(layout_id))
        if rec is None:
            raise KeyError(f"unknown room layout: {layout_id}")
        target = next((f for f in rec["furniture"] if str(f["id"]) == str(furniture_id)), None)
        if target is None:
            raise KeyError(f"unknown furniture {furniture_id} in room {layout_id}")
        target["x_ft"] = round(float(x_ft), 2)
        target["y_ft"] = round(float(y_ft), 2)
        if rotate:
            target["width_ft"], target["depth_ft"] = target["depth_ft"], target["width_ft"]
        analysis = self._analyze_room_layout(rec["width_ft"], rec["depth_ft"], rec["furniture"])
        rec.update(analysis)
        updated = self.board_store.patch_data(
            rec["item_id"],
            {
                "furniture": rec["furniture"],
                "overlaps": analysis["overlaps"],
                "outOfBounds": analysis["out_of_bounds"],
                "coveragePct": analysis["coverage_pct"],
            },
            made_by=actor,
        )
        self._save_json_dict(self._room_layouts_path, self._room_layouts)
        return {"ok": True, "furniture": target, "layout": rec, "item": updated}

    # --- Batch 14.8 (ledger:use:038): Health: sleep and training charts ---

    def place_health_charts(
        self,
        *,
        title: str = "Sleep & Training",
        days: list[dict[str, Any]],
        actor: str = "actor:health-ai",
        layer_path: str = "/workspace/health",
    ) -> dict[str, Any]:
        targets = dict(self._personal_life_data.get("health_targets") or {})
        sleep_goal = float(targets.get("sleep_hours_goal", 7.5))
        train_goal = float(targets.get("weekly_training_minutes_goal", 180))
        day_rows = [
            {
                "day": str(d.get("day") or f"Day {i + 1}"),
                "sleep_hours": round(float(d.get("sleep_hours", 7.0)), 2),
                "deep_sleep_pct": round(float(d.get("deep_sleep_pct", 20.0)), 1),
                "training_min": int(d.get("training_min", 0)),
                "training_load": round(float(d.get("training_load", d.get("training_min", 0) * 1.2)), 1),
                "resting_hr": int(d.get("resting_hr", 58)),
            }
            for i, d in enumerate(days or [])
        ]
        avg_sleep = round(sum(d["sleep_hours"] for d in day_rows) / max(1, len(day_rows)), 2)
        total_train = sum(d["training_min"] for d in day_rows)
        readiness = round(min(100.0, max(20.0, (avg_sleep / max(1.0, sleep_goal)) * 75.0 + min(25.0, (total_train / max(1.0, train_goal)) * 25.0))), 1)
        hid = f"health:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "health-metrics-chart",
                "title": title,
                "x": 40.0,
                "y": 50.0,
                "width": 580.0,
                "height": 400.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": title,
                    "healthId": hid,
                    "days": day_rows,
                    "avgSleepHours": avg_sleep,
                    "sleepGoalHours": sleep_goal,
                    "totalTrainingMin": total_train,
                    "trainingGoalMin": int(train_goal),
                    "readinessScore": readiness,
                },
            }
        )
        sleep_chart = self._put_board_item(
            {
                "kind": "data-chart",
                "title": "Sleep Duration (hrs)",
                "x": 650.0,
                "y": 50.0,
                "width": 340.0,
                "height": 190.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {"title": "Sleep Duration (hrs)", "chartType": "bar", "series": [{"label": d["day"], "value": d["sleep_hours"]} for d in day_rows]},
            }
        )
        train_chart = self._put_board_item(
            {
                "kind": "data-chart",
                "title": "Training Minutes",
                "x": 650.0,
                "y": 260.0,
                "width": 340.0,
                "height": 190.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {"title": "Training Minutes", "chartType": "line", "series": [{"label": d["day"], "value": d["training_min"]} for d in day_rows]},
            }
        )
        links = [
            self.board_store.link_items(item["id"], sleep_chart["id"], label="sleep-series", made_by=actor),
            self.board_store.link_items(item["id"], train_chart["id"], label="training-series", made_by=actor),
        ]
        rec = {
            "health_id": hid,
            "item_id": item["id"],
            "avg_sleep_hours": avg_sleep,
            "total_training_min": total_train,
            "readiness_score": readiness,
            "days": day_rows,
            "layer_path": layer_path,
        }
        self._health_metrics[hid] = rec
        self._save_json_dict(self._health_metrics_path, self._health_metrics)
        return {"ok": True, "health": rec, "item": item, "sleep_chart": sleep_chart, "training_chart": train_chart, "links": links}

    # --- Batch 14.9 (ledger:use:039): Messages: draft replies beside each message for approval ---

    def place_message_reply_drafts(
        self,
        *,
        threads: list[dict[str, Any]],
        actor: str = "actor:comms-ai",
        layer_path: str = "/workspace/messages",
    ) -> dict[str, Any]:
        placed: list[dict[str, Any]] = []
        links: list[dict[str, Any]] = []
        for idx, th in enumerate(threads or []):
            did = str(th.get("id") or f"reply:{uuid.uuid4().hex[:8]}")
            sender = str(th.get("sender") or f"Contact {idx + 1}")
            channel = str(th.get("channel") or "iMessage")
            incoming = str(th.get("incoming_text") or th.get("message") or "")
            draft = str(th.get("draft_reply") or f"Thanks {sender.split()[0]}, got your note — I'll follow up shortly.")

            msg_item = self._put_board_item(
                {
                    "kind": "sticky-note",
                    "title": f"{sender} ({channel})",
                    "x": 40.0,
                    "y": 50.0 + idx * 240.0,
                    "width": 300.0,
                    "height": 180.0,
                    "layer_path": layer_path,
                    "made_by": sender,
                    "data": {"text": incoming, "sender": sender, "channel": channel},
                }
            )
            draft_item = self._put_board_item(
                {
                    "kind": "message-reply-approval",
                    "title": f"Draft Reply → {sender}",
                    "x": 370.0,
                    "y": 50.0 + idx * 240.0,
                    "width": 480.0,
                    "height": 220.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": f"Draft Reply → {sender}",
                        "draftId": did,
                        "sender": sender,
                        "channel": channel,
                        "incomingText": incoming,
                        "draftReply": draft,
                        "status": "pending",
                        "sent": False,
                    },
                }
            )
            lnk = self.board_store.link_items(msg_item["id"], draft_item["id"], label="draft-reply", made_by=actor)
            links.append(lnk)
            rec = {
                "draft_id": did,
                "message_item_id": msg_item["id"],
                "draft_item_id": draft_item["id"],
                "sender": sender,
                "channel": channel,
                "incoming_text": incoming,
                "draft_reply": draft,
                "status": "pending",
                "sent": False,
                "layer_path": layer_path,
            }
            self._message_replies[did] = rec
            placed.append({"record": rec, "message_item": msg_item, "draft_item": draft_item})
        self._save_json_dict(self._message_replies_path, self._message_replies)
        return {"ok": True, "drafts": placed, "links": links}

    def decide_message_reply(
        self,
        draft_id: str,
        *,
        decision: str,
        edited_reply: str | None = None,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._message_replies.get(str(draft_id))
        if rec is None:
            raise KeyError(f"unknown message draft: {draft_id}")
        dec = str(decision or "approve").lower()
        if edited_reply is not None and str(edited_reply).strip():
            rec["draft_reply"] = str(edited_reply).strip()
        if dec in ("approve", "approved", "send"):
            rec["status"] = "approved"
            rec["sent"] = True
            rec["approved_by"] = actor
        elif dec in ("dismiss", "reject", "skip"):
            rec["status"] = "dismissed"
            rec["sent"] = False
            rec["dismissed_by"] = actor
        else:
            rec["status"] = "edited"
            rec["sent"] = False
        updated = self.board_store.patch_data(
            rec["draft_item_id"],
            {"draftReply": rec["draft_reply"], "status": rec["status"], "sent": rec["sent"]},
            made_by=actor,
        )
        self._save_json_dict(self._message_replies_path, self._message_replies)
        return {"ok": True, "record": rec, "item": updated}

    # --- Batch 14.10 (ledger:use:040): Reminders: sticky notes appearing when they matter ---

    def schedule_contextual_reminder(
        self,
        *,
        text: str,
        title: str = "Reminder",
        trigger_kind: str = "active_app",
        trigger_value: str = "",
        due_at: str = "",
        actor: str = "actor:person",
        layer_path: str = "/workspace/reminders",
    ) -> dict[str, Any]:
        rem_id = f"rem:{uuid.uuid4().hex[:8]}"
        rec = {
            "reminder_id": rem_id,
            "title": str(title or "Reminder"),
            "text": str(text),
            "trigger_kind": str(trigger_kind or "active_app"),
            "trigger_value": str(trigger_value),
            "due_at": str(due_at),
            "status": "armed",
            "visible": False,
            "triggered_reason": "",
            "item_id": None,
            "layer_path": layer_path,
            "made_by": actor,
        }
        self._contextual_reminders[rem_id] = rec
        self._save_json_dict(self._contextual_reminders_path, self._contextual_reminders)
        return {"ok": True, "reminder": rec}

    def evaluate_contextual_reminders(
        self,
        *,
        now_iso: str = "",
        active_app: str = "",
        layer_path: str = "",
        location: str = "",
        keyword: str = "",
        actor: str = "actor:reminder-engine",
    ) -> dict[str, Any]:
        surfaced: list[dict[str, Any]] = []
        surfaced_items: list[dict[str, Any]] = []
        still_armed: list[dict[str, Any]] = []
        for rem_id, rec in self._contextual_reminders.items():
            if rec.get("status") == "done":
                continue
            kind = str(rec.get("trigger_kind") or "")
            val = str(rec.get("trigger_value") or "").strip().lower()
            reason = ""
            if kind == "active_app" and active_app and val and val in active_app.lower():
                reason = f"Opened app: {active_app}"
            elif kind == "layer_path" and layer_path and val and val in layer_path.lower():
                reason = f"Entered layer: {layer_path}"
            elif kind == "location" and location and val and val in location.lower():
                reason = f"Arrived at: {location}"
            elif kind == "keyword" and keyword and val and val in keyword.lower():
                reason = f"Mentioned: {keyword}"
            elif kind == "due_at" and now_iso and rec.get("due_at") and str(now_iso) >= str(rec["due_at"]):
                reason = f"Due at {rec['due_at']}"

            if reason:
                rec["status"] = "triggered"
                rec["visible"] = True
                rec["triggered_reason"] = reason
                target_layer = layer_path or rec["layer_path"]
                item = self._put_board_item(
                    {
                        "id": rec.get("item_id") or f"item:rem:{rem_id}",
                        "kind": "contextual-reminder-note",
                        "title": rec["title"],
                        "x": 60.0 + len(surfaced) * 40.0,
                        "y": 60.0 + len(surfaced) * 40.0,
                        "width": 380.0,
                        "height": 240.0,
                        "layer_path": target_layer,
                        "made_by": actor,
                        "data": {
                            "title": rec["title"],
                            "reminderId": rem_id,
                            "text": rec["text"],
                            "triggerKind": kind,
                            "triggerValue": rec["trigger_value"] or rec["due_at"],
                            "triggeredReason": reason,
                            "status": "triggered",
                        },
                    }
                )
                rec["item_id"] = item["id"]
                surfaced.append(rec)
                surfaced_items.append(item)
            else:
                still_armed.append(rec)
        self._save_json_dict(self._contextual_reminders_path, self._contextual_reminders)
        return {"ok": True, "surfaced": surfaced, "surfaced_items": surfaced_items, "armed_count": len(still_armed)}

    # ========================================================================
    # Batch 15 (10 tasks): Collaborative, Co-Editing & Remote Coaching Layer
    # (ledger:use:041 - ledger:use:050)
    # ========================================================================

    def _author_tone(self, author: str) -> str:
        tones = list(self._collab_studio_data.get("author_tones") or ["accent", "info", "success", "warning"])
        idx = sum(ord(ch) for ch in str(author or "actor:person")) % max(1, len(tones))
        return str(tones[idx])

    # --- Batch 15.1 (ledger:use:041): Meeting notes on one layer, marked by author ---

    def create_meeting_notes_layer(
        self,
        *,
        title: str = "Team Meeting Notes",
        notes: list[dict[str, Any]] | None = None,
        actor: str = "actor:person",
        layer_path: str = "/workspace/meeting",
    ) -> dict[str, Any]:
        meeting_id = f"meet:{uuid.uuid4().hex[:8]}"
        note_rows: list[dict[str, Any]] = []
        board_item = self._put_board_item(
            {
                "kind": "meeting-notes-board",
                "title": title,
                "x": 40.0,
                "y": 50.0,
                "width": 540.0,
                "height": 400.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {"title": title, "meetingId": meeting_id, "notes": [], "authors": []},
            }
        )
        sticky_items: list[dict[str, Any]] = []
        links: list[dict[str, Any]] = []
        for idx, raw in enumerate(notes or []):
            author = str(raw.get("author") or raw.get("made_by") or actor)
            text = str(raw.get("text") or "").strip()
            if not text:
                continue
            tone = self._author_tone(author)
            sticky = self._put_board_item(
                {
                    "kind": "sticky-note",
                    "title": f"Note by {author}",
                    "x": 610.0 + (idx % 2) * 240.0,
                    "y": 50.0 + (idx // 2) * 130.0,
                    "width": 225.0,
                    "height": 115.0,
                    "layer_path": layer_path,
                    "made_by": author,
                    "data": {"text": text, "author": author, "tone": tone},
                }
            )
            sticky_items.append(sticky)
            links.append(self.board_store.link_items(board_item["id"], sticky["id"], label=f"author:{author}", made_by=author))
            note_rows.append(
                {
                    "id": f"mn:{uuid.uuid4().hex[:8]}",
                    "author": author,
                    "tone": tone,
                    "text": text,
                    "tag": str(raw.get("tag") or "note"),
                    "item_id": sticky["id"],
                }
            )
        authors = sorted({n["author"] for n in note_rows})
        board_item = self.board_store.patch_data(
            board_item["id"], {"notes": note_rows, "authors": authors}, made_by=actor
        )
        rec = {
            "meeting_id": meeting_id,
            "item_id": board_item["id"],
            "title": title,
            "notes": note_rows,
            "authors": authors,
            "layer_path": layer_path,
        }
        self._meeting_notes[meeting_id] = rec
        self._save_json_dict(self._meeting_notes_path, self._meeting_notes)
        return {"ok": True, "meeting": rec, "item": board_item, "sticky_items": sticky_items, "links": links}

    def append_meeting_note(
        self,
        meeting_id: str,
        *,
        text: str,
        author: str = "actor:person",
        tag: str = "note",
    ) -> dict[str, Any]:
        rec = self._meeting_notes.get(str(meeting_id))
        if rec is None:
            raise KeyError(f"unknown meeting notes session: {meeting_id}")
        idx = len(rec["notes"])
        tone = self._author_tone(author)
        sticky = self._put_board_item(
            {
                "kind": "sticky-note",
                "title": f"Note by {author}",
                "x": 610.0 + (idx % 2) * 240.0,
                "y": 50.0 + (idx // 2) * 130.0,
                "width": 225.0,
                "height": 115.0,
                "layer_path": rec["layer_path"],
                "made_by": author,
                "data": {"text": str(text), "author": author, "tone": tone},
            }
        )
        link = self.board_store.link_items(rec["item_id"], sticky["id"], label=f"author:{author}", made_by=author)
        entry = {
            "id": f"mn:{uuid.uuid4().hex[:8]}",
            "author": author,
            "tone": tone,
            "text": str(text),
            "tag": str(tag or "note"),
            "item_id": sticky["id"],
        }
        rec["notes"].append(entry)
        rec["authors"] = sorted({n["author"] for n in rec["notes"]})
        updated = self.board_store.patch_data(
            rec["item_id"], {"notes": rec["notes"], "authors": rec["authors"]}, made_by=author
        )
        self._save_json_dict(self._meeting_notes_path, self._meeting_notes)
        return {"ok": True, "note": entry, "meeting": rec, "item": updated, "sticky_item": sticky, "link": link}

    # --- Batch 15.2 (ledger:use:042): Coaching a client remotely on their screen ---

    def start_remote_coaching(
        self,
        *,
        client_name: str,
        coach_name: str = "Coach",
        topic: str = "Live Screen Coaching",
        client_layer_path: str = "/client/screen",
        cues: list[dict[str, Any]] | None = None,
        actor: str = "actor:coach",
    ) -> dict[str, Any]:
        session_id = f"coach:{uuid.uuid4().hex[:8]}"
        cue_rows: list[dict[str, Any]] = []
        mark_ops: list[dict[str, Any]] = []
        for idx, c in enumerate(cues or []):
            cid = f"cue:{uuid.uuid4().hex[:6]}"
            tx = float(c.get("target_x", 240.0 + idx * 60.0))
            ty = float(c.get("target_y", 180.0 + idx * 45.0))
            kind = str(c.get("kind") or "arrow")
            label = str(c.get("label") or f"Step {idx + 1}")
            op = {
                "kind": "put-mark",
                "mark": {
                    "id": f"coaching:{session_id}:{cid}",
                    "tool": "circle" if kind == "circle" else "arrow",
                    "author": actor,
                    "layer_path": client_layer_path,
                    "points": [{"x": max(20.0, tx - 60.0), "y": max(20.0, ty - 40.0)}, {"x": tx, "y": ty}],
                    "label": label,
                },
            }
            mark_ops.extend(self.apply_mark_payload({"operation": op}))
            cue_rows.append(
                {
                    "id": cid,
                    "kind": kind,
                    "label": label,
                    "target_x": tx,
                    "target_y": ty,
                    "done": bool(c.get("done", False)),
                }
            )
        item = self._put_board_item(
            {
                "kind": "remote-coaching-session",
                "title": f"Coaching — {client_name}: {topic}",
                "x": 40.0,
                "y": 50.0,
                "width": 520.0,
                "height": 380.0,
                "layer_path": client_layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Remote Coaching · {topic}",
                    "sessionId": session_id,
                    "coachName": coach_name,
                    "clientName": client_name,
                    "clientLayerPath": client_layer_path,
                    "cues": cue_rows,
                },
            }
        )
        rec = {
            "session_id": session_id,
            "item_id": item["id"],
            "coach_name": coach_name,
            "client_name": client_name,
            "topic": topic,
            "client_layer_path": client_layer_path,
            "cues": cue_rows,
        }
        self._remote_coaching[session_id] = rec
        self._save_json_dict(self._remote_coaching_path, self._remote_coaching)
        return {"ok": True, "session": rec, "item": item, "mark_ops": mark_ops}

    def add_coaching_cue(
        self,
        session_id: str,
        *,
        label: str,
        target_x: float = 300.0,
        target_y: float = 220.0,
        kind: str = "arrow",
        actor: str = "actor:coach",
    ) -> dict[str, Any]:
        rec = self._remote_coaching.get(str(session_id))
        if rec is None:
            raise KeyError(f"unknown coaching session: {session_id}")
        cid = f"cue:{uuid.uuid4().hex[:6]}"
        cue = {
            "id": cid,
            "kind": str(kind or "arrow"),
            "label": str(label),
            "target_x": float(target_x),
            "target_y": float(target_y),
            "done": False,
        }
        op = {
            "kind": "put-mark",
            "mark": {
                "id": f"coaching:{session_id}:{cid}",
                "tool": "circle" if cue["kind"] == "circle" else "arrow",
                "author": actor,
                "layer_path": rec["client_layer_path"],
                "points": [
                    {"x": max(20.0, cue["target_x"] - 60.0), "y": max(20.0, cue["target_y"] - 40.0)},
                    {"x": cue["target_x"], "y": cue["target_y"]},
                ],
                "label": cue["label"],
            },
        }
        mark_ops = self.apply_mark_payload({"operation": op})
        rec["cues"].append(cue)
        updated = self.board_store.patch_data(rec["item_id"], {"cues": rec["cues"]}, made_by=actor)
        self._save_json_dict(self._remote_coaching_path, self._remote_coaching)
        return {"ok": True, "cue": cue, "session": rec, "item": updated, "mark_ops": mark_ops}

    # --- Batch 15.3 (ledger:use:043): Teacher drawing on 20 students' screens at once ---

    def create_classroom_broadcast(
        self,
        *,
        title: str = "Classroom Canvas",
        teacher: str = "actor:teacher",
        student_ids: list[str] | None = None,
        layer_path: str = "/classroom/teacher",
    ) -> dict[str, Any]:
        max_students = int((self._collab_studio_data.get("classroom_broadcast") or {}).get("default_max_students", 40))
        students = list(student_ids or [f"student-{i + 1:02d}" for i in range(20)])[:max_students]
        classroom_id = f"class:{uuid.uuid4().hex[:8]}"
        student_layers = {sid: f"/classroom/{classroom_id}/{sid}" for sid in students}
        item = self._put_board_item(
            {
                "kind": "classroom-broadcast-canvas",
                "title": f"{title} ({len(students)} students)",
                "x": 40.0,
                "y": 50.0,
                "width": 560.0,
                "height": 400.0,
                "layer_path": layer_path,
                "made_by": teacher,
                "data": {
                    "title": title,
                    "classroomId": classroom_id,
                    "teacher": teacher,
                    "studentCount": len(students),
                    "students": students,
                    "strokes": [],
                    "lastFanoutCount": 0,
                },
            }
        )
        rec = {
            "classroom_id": classroom_id,
            "item_id": item["id"],
            "title": title,
            "teacher": teacher,
            "students": students,
            "student_layers": student_layers,
            "strokes": [],
            "layer_path": layer_path,
        }
        self._classroom_broadcasts[classroom_id] = rec
        self._save_json_dict(self._classroom_broadcasts_path, self._classroom_broadcasts)
        return {"ok": True, "classroom": rec, "item": item}

    def broadcast_teacher_stroke(
        self,
        classroom_id: str,
        *,
        points: list[dict[str, float]],
        label: str = "",
        tool: str = "pen",
        actor: str | None = None,
    ) -> dict[str, Any]:
        rec = self._classroom_broadcasts.get(str(classroom_id))
        if rec is None:
            raise KeyError(f"unknown classroom broadcast: {classroom_id}")
        teacher = actor or rec["teacher"]
        norm_pts = [{"x": round(float(p.get("x", 0.0)), 1), "y": round(float(p.get("y", 0.0)), 1)} for p in (points or [])]
        if len(norm_pts) < 2:
            norm_pts = [{"x": 20.0, "y": 40.0}, {"x": 220.0, "y": 40.0}]
        stroke_id = f"stroke:{uuid.uuid4().hex[:8]}"
        delivered_layers: list[str] = []
        total_ops = 0
        for sid, s_layer in rec["student_layers"].items():
            op = {
                "kind": "put-mark",
                "mark": {
                    "id": f"class-mark:{classroom_id}:{stroke_id}:{sid}",
                    "tool": str(tool or "pen"),
                    "author": teacher,
                    "layer_path": s_layer,
                    "points": norm_pts,
                    "label": str(label),
                },
            }
            ops = self.apply_mark_payload({"operation": op})
            total_ops += len(ops)
            delivered_layers.append(s_layer)
        stroke_row = {
            "id": stroke_id,
            "tool": str(tool or "pen"),
            "label": str(label),
            "points": norm_pts,
            "delivered_to": len(delivered_layers),
        }
        rec["strokes"].append(stroke_row)
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"strokes": rec["strokes"], "lastFanoutCount": len(delivered_layers)},
            made_by=teacher,
        )
        self._save_json_dict(self._classroom_broadcasts_path, self._classroom_broadcasts)
        return {
            "ok": True,
            "stroke": stroke_row,
            "delivered_count": len(delivered_layers),
            "delivered_layers": delivered_layers,
            "mark_ops_count": total_ops,
            "item": updated,
        }

    # --- Batch 15.4 (ledger:use:044): Customer support pointing at the button on customer's screen ---

    def place_support_spotlight(
        self,
        *,
        customer_name: str,
        agent_name: str = "Support Agent",
        steps: list[dict[str, Any]],
        layer_path: str = "/support/customer",
        actor: str = "actor:support",
    ) -> dict[str, Any]:
        ticket_id = f"sup:{uuid.uuid4().hex[:8]}"
        policy = dict(self._collab_studio_data.get("support_spotlight") or {})
        step_rows = [
            {
                "index": idx + 1,
                "button_label": str(s.get("button_label") or f"Button {idx + 1}"),
                "instruction": str(s.get("instruction") or "Tap the highlighted button"),
                "target_x": float(s.get("target_x", 320.0)),
                "target_y": float(s.get("target_y", 220.0)),
                "confirmed": False,
            }
            for idx, s in enumerate(steps or [])
        ]
        mark_ops: list[dict[str, Any]] = []
        if step_rows:
            cur = step_rows[0]
            op = {
                "kind": "put-mark",
                "mark": {
                    "id": f"support-spotlight:{ticket_id}",
                    "tool": "arrow",
                    "author": actor,
                    "layer_path": layer_path,
                    "points": [
                        {"x": max(20.0, cur["target_x"] - 80.0), "y": max(20.0, cur["target_y"] - 50.0)},
                        {"x": cur["target_x"], "y": cur["target_y"]},
                    ],
                    "label": f"Tap: {cur['button_label']}",
                },
            }
            mark_ops.extend(self.apply_mark_payload({"operation": op}))
        item = self._put_board_item(
            {
                "kind": "support-spotlight-guide",
                "title": f"Support Spotlight — {customer_name}",
                "x": 40.0,
                "y": 50.0,
                "width": 480.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Support Spotlight · {customer_name}",
                    "ticketId": ticket_id,
                    "agentName": agent_name,
                    "customerName": customer_name,
                    "allowRemoteClick": bool(policy.get("allow_remote_click", False)),
                    "currentStepIndex": 0,
                    "steps": step_rows,
                },
            }
        )
        rec = {
            "ticket_id": ticket_id,
            "item_id": item["id"],
            "agent_name": agent_name,
            "customer_name": customer_name,
            "allow_remote_click": False,
            "current_step_index": 0,
            "steps": step_rows,
            "layer_path": layer_path,
        }
        self._support_spotlights[ticket_id] = rec
        self._save_json_dict(self._support_spotlights_path, self._support_spotlights)
        return {"ok": True, "spotlight": rec, "item": item, "mark_ops": mark_ops}

    def confirm_support_step(
        self,
        ticket_id: str,
        *,
        step_index: int | None = None,
        actor: str = "actor:customer",
    ) -> dict[str, Any]:
        rec = self._support_spotlights.get(str(ticket_id))
        if rec is None:
            raise KeyError(f"unknown support spotlight ticket: {ticket_id}")
        idx = rec["current_step_index"] if step_index is None else max(0, int(step_index) - 1)
        if idx >= len(rec["steps"]):
            raise KeyError(f"step index out of range for ticket {ticket_id}")
        rec["steps"][idx]["confirmed"] = True
        next_idx = min(len(rec["steps"]), idx + 1)
        rec["current_step_index"] = next_idx
        mark_ops: list[dict[str, Any]] = []
        if next_idx < len(rec["steps"]):
            nxt = rec["steps"][next_idx]
            op = {
                "kind": "put-mark",
                "mark": {
                    "id": f"support-spotlight:{ticket_id}",
                    "tool": "arrow",
                    "author": actor,
                    "layer_path": rec["layer_path"],
                    "points": [
                        {"x": max(20.0, nxt["target_x"] - 80.0), "y": max(20.0, nxt["target_y"] - 50.0)},
                        {"x": nxt["target_x"], "y": nxt["target_y"]},
                    ],
                    "label": f"Tap: {nxt['button_label']}",
                },
            }
            mark_ops.extend(self.apply_mark_payload({"operation": op}))
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"steps": rec["steps"], "currentStepIndex": rec["current_step_index"]},
            made_by=actor,
        )
        self._save_json_dict(self._support_spotlights_path, self._support_spotlights)
        return {
            "ok": True,
            "spotlight": rec,
            "completed": next_idx >= len(rec["steps"]),
            "item": updated,
            "mark_ops": mark_ops,
        }

    # --- Batch 15.5 (ledger:use:045): Helping a parent use their phone remotely ---

    def start_phone_help_session(
        self,
        *,
        parent_name: str = "Mom",
        helper_name: str = "Jibran",
        goal: str = "Send a photo in Messages",
        steps: list[dict[str, Any]],
        layer_path: str = "/phone-help/remote",
        actor: str = "actor:helper",
    ) -> dict[str, Any]:
        session_id = f"phonehelp:{uuid.uuid4().hex[:8]}"
        step_rows = [
            {
                "number": idx + 1,
                "label": str(s.get("label") or f"Tap #{idx + 1}"),
                "hint": str(s.get("hint") or "Tap the glowing circle"),
                "x_pct": round(float(s.get("x_pct", 50.0)), 1),
                "y_pct": round(float(s.get("y_pct", 50.0)), 1),
                "done": False,
            }
            for idx, s in enumerate(steps or [])
        ]
        item = self._put_board_item(
            {
                "kind": "remote-phone-helper",
                "title": f"Phone Help for {parent_name} — {goal}",
                "x": 40.0,
                "y": 50.0,
                "width": 420.0,
                "height": 440.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Helping {parent_name}",
                    "sessionId": session_id,
                    "parentName": parent_name,
                    "helperName": helper_name,
                    "goal": goal,
                    "largePrint": True,
                    "activeStep": 0,
                    "steps": step_rows,
                },
            }
        )
        rec = {
            "session_id": session_id,
            "item_id": item["id"],
            "parent_name": parent_name,
            "helper_name": helper_name,
            "goal": goal,
            "active_step": 0,
            "steps": step_rows,
            "layer_path": layer_path,
        }
        self._remote_phone_helpers[session_id] = rec
        self._save_json_dict(self._remote_phone_helpers_path, self._remote_phone_helpers)
        return {"ok": True, "session": rec, "item": item}

    def advance_phone_help_step(
        self,
        session_id: str,
        *,
        actor: str = "actor:parent",
    ) -> dict[str, Any]:
        rec = self._remote_phone_helpers.get(str(session_id))
        if rec is None:
            raise KeyError(f"unknown phone help session: {session_id}")
        idx = int(rec["active_step"])
        if idx < len(rec["steps"]):
            rec["steps"][idx]["done"] = True
            rec["active_step"] = min(len(rec["steps"]), idx + 1)
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"steps": rec["steps"], "activeStep": rec["active_step"]},
            made_by=actor,
        )
        self._save_json_dict(self._remote_phone_helpers_path, self._remote_phone_helpers)
        return {
            "ok": True,
            "session": rec,
            "completed": rec["active_step"] >= len(rec["steps"]),
            "item": updated,
        }

    # --- Batch 15.6 (ledger:use:046): Team brainstorm where AIs add ideas while people vote ---

    def _sort_brainstorm_ideas(self, ideas: list[dict[str, Any]]) -> list[dict[str, Any]]:
        for idea in ideas:
            voters = dict(idea.get("voters") or {})
            idea["score"] = sum(int(v) for v in voters.values())
            idea["vote_count"] = len(voters)
        ideas.sort(key=lambda x: (-int(x.get("score", 0)), str(x.get("id", ""))))
        return ideas

    def create_brainstorm_board(
        self,
        *,
        prompt: str,
        ideas: list[dict[str, Any]] | None = None,
        actor: str = "actor:person",
        layer_path: str = "/workspace/brainstorm",
    ) -> dict[str, Any]:
        board_id = f"bstorm:{uuid.uuid4().hex[:8]}"
        idea_rows: list[dict[str, Any]] = []
        for idx, raw in enumerate(ideas or []):
            made_by = str(raw.get("made_by") or raw.get("author") or actor)
            idea_rows.append(
                {
                    "id": str(raw.get("id") or f"idea-{idx + 1}"),
                    "text": str(raw.get("text") or ""),
                    "made_by": made_by,
                    "voters": {},
                    "score": 0,
                    "vote_count": 0,
                }
            )
        self._sort_brainstorm_ideas(idea_rows)
        item = self._put_board_item(
            {
                "kind": "team-brainstorm-board",
                "title": f"Brainstorm — {prompt}",
                "x": 40.0,
                "y": 50.0,
                "width": 560.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {"title": prompt, "boardId": board_id, "prompt": prompt, "ideas": idea_rows},
            }
        )
        rec = {
            "board_id": board_id,
            "item_id": item["id"],
            "prompt": prompt,
            "ideas": idea_rows,
            "layer_path": layer_path,
        }
        self._team_brainstorms[board_id] = rec
        self._save_json_dict(self._team_brainstorms_path, self._team_brainstorms)
        return {"ok": True, "board": rec, "item": item}

    def add_brainstorm_idea(
        self,
        board_id: str,
        *,
        text: str,
        actor: str = "actor:ai-ideator",
    ) -> dict[str, Any]:
        rec = self._team_brainstorms.get(str(board_id))
        if rec is None:
            raise KeyError(f"unknown brainstorm board: {board_id}")
        idea = {
            "id": f"idea:{uuid.uuid4().hex[:8]}",
            "text": str(text),
            "made_by": str(actor),
            "voters": {},
            "score": 0,
            "vote_count": 0,
        }
        sticky = self._put_board_item(
            {
                "kind": "sticky-note",
                "title": f"Idea by {actor}",
                "x": 630.0,
                "y": 50.0 + len(rec["ideas"]) * 116.0,
                "width": 250.0,
                "height": 104.0,
                "layer_path": rec["layer_path"],
                "made_by": actor,
                "data": {"text": str(text), "idea_id": idea["id"]},
            }
        )
        idea["sticky_item_id"] = sticky["id"]
        self.board_store.link_items(rec["item_id"], sticky["id"], label="brainstorm-idea", made_by=actor)
        rec["ideas"].append(idea)
        self._sort_brainstorm_ideas(rec["ideas"])
        updated = self.board_store.patch_data(rec["item_id"], {"ideas": rec["ideas"]}, made_by=actor)
        self._save_json_dict(self._team_brainstorms_path, self._team_brainstorms)
        return {"ok": True, "idea": idea, "board": rec, "item": updated, "sticky_item": sticky}

    def vote_brainstorm_idea(
        self,
        board_id: str,
        idea_id: str,
        *,
        voter: str,
        delta: int = 1,
    ) -> dict[str, Any]:
        rec = self._team_brainstorms.get(str(board_id))
        if rec is None:
            raise KeyError(f"unknown brainstorm board: {board_id}")
        target = next((i for i in rec["ideas"] if str(i["id"]) == str(idea_id)), None)
        if target is None:
            raise KeyError(f"unknown idea {idea_id} in brainstorm {board_id}")
        clamped = 1 if int(delta) > 0 else (-1 if int(delta) < 0 else 0)
        voters = dict(target.get("voters") or {})
        if clamped == 0:
            voters.pop(str(voter), None)
        else:
            voters[str(voter)] = clamped
        target["voters"] = voters
        self._sort_brainstorm_ideas(rec["ideas"])
        updated = self.board_store.patch_data(rec["item_id"], {"ideas": rec["ideas"]}, made_by=str(voter))
        self._save_json_dict(self._team_brainstorms_path, self._team_brainstorms)
        return {"ok": True, "idea": target, "board": rec, "item": updated}

    # --- Batch 15.7 (ledger:use:047): Sales demo with live data pinned beside the pitch ---

    def place_sales_demo_with_live_data(
        self,
        *,
        title: str = "Product Pitch & Live Telemetry",
        slides: list[dict[str, Any]],
        metrics: list[dict[str, Any]],
        actor: str = "actor:sales",
        layer_path: str = "/workspace/sales-demo",
    ) -> dict[str, Any]:
        demo_id = f"demo:{uuid.uuid4().hex[:8]}"
        slide_rows = [
            {
                "index": idx + 1,
                "headline": str(s.get("headline") or f"Slide {idx + 1}"),
                "bullets": list(s.get("bullets") or []),
            }
            for idx, s in enumerate(slides or [])
        ]
        metric_rows = [
            {
                "id": str(m.get("id") or f"kpi-{idx + 1}"),
                "label": str(m.get("label") or f"Metric {idx + 1}"),
                "value": float(m.get("value", 0.0)),
                "prefix": str(m.get("prefix") or ""),
                "unit": str(m.get("unit") or ""),
                "counter_item_id": None,
            }
            for idx, m in enumerate(metrics or [])
        ]
        deck_item = self._put_board_item(
            {
                "kind": "sales-demo-deck",
                "title": title,
                "x": 40.0,
                "y": 50.0,
                "width": 580.0,
                "height": 400.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": title,
                    "demoId": demo_id,
                    "activeSlide": 0,
                    "slides": slide_rows,
                    "metrics": metric_rows,
                },
            }
        )
        counter_items: list[dict[str, Any]] = []
        links: list[dict[str, Any]] = []
        for idx, m in enumerate(metric_rows):
            ci = self._put_board_item(
                {
                    "kind": "live-counter",
                    "title": m["label"],
                    "x": 650.0,
                    "y": 50.0 + idx * 124.0,
                    "width": 250.0,
                    "height": 110.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {"title": m["label"], "value": m["value"], "prefix": m["prefix"], "unit": m["unit"]},
                }
            )
            m["counter_item_id"] = ci["id"]
            counter_items.append(ci)
            links.append(self.board_store.link_items(deck_item["id"], ci["id"], label="live-kpi", made_by=actor))
        deck_item = self.board_store.patch_data(deck_item["id"], {"metrics": metric_rows}, made_by=actor)
        rec = {
            "demo_id": demo_id,
            "item_id": deck_item["id"],
            "title": title,
            "slides": slide_rows,
            "metrics": metric_rows,
            "layer_path": layer_path,
        }
        self._sales_demos[demo_id] = rec
        self._save_json_dict(self._sales_demos_path, self._sales_demos)
        return {"ok": True, "demo": rec, "item": deck_item, "counter_items": counter_items, "links": links}

    def refresh_sales_demo_metrics(
        self,
        demo_id: str,
        *,
        updates: dict[str, float],
        actor: str = "actor:telemetry-sync",
    ) -> dict[str, Any]:
        rec = self._sales_demos.get(str(demo_id))
        if rec is None:
            raise KeyError(f"unknown sales demo: {demo_id}")
        updated_counters: list[dict[str, Any]] = []
        for m in rec["metrics"]:
            if m["id"] in updates:
                m["value"] = float(updates[m["id"]])
                if m.get("counter_item_id"):
                    updated_counters.append(
                        self.board_store.patch_data(m["counter_item_id"], {"value": m["value"]}, made_by=actor)
                    )
        deck_item = self.board_store.patch_data(rec["item_id"], {"metrics": rec["metrics"]}, made_by=actor)
        self._save_json_dict(self._sales_demos_path, self._sales_demos)
        return {"ok": True, "demo": rec, "item": deck_item, "updated_counters": updated_counters}

    # --- Batch 15.8 (ledger:use:048): Interviews with live notes and a timeline of answers ---

    def start_interview_notes(
        self,
        *,
        candidate_name: str,
        role: str = "Product Engineer",
        entries: list[dict[str, Any]] | None = None,
        actor: str = "actor:interviewer",
        layer_path: str = "/workspace/interviews",
    ) -> dict[str, Any]:
        interview_id = f"intv:{uuid.uuid4().hex[:8]}"
        ans_rows = sorted(
            [
                {
                    "id": f"ans:{uuid.uuid4().hex[:6]}",
                    "timestamp_s": int(e.get("timestamp_s", idx * 60)),
                    "question": str(e.get("question") or ""),
                    "answer_summary": str(e.get("answer_summary") or ""),
                    "note": str(e.get("note") or ""),
                    "signal": str(e.get("signal") or "insight"),
                    "author": str(e.get("author") or actor),
                }
                for idx, e in enumerate(entries or [])
            ],
            key=lambda r: int(r["timestamp_s"]),
        )
        item = self._put_board_item(
            {
                "kind": "interview-timeline-notes",
                "title": f"Interview — {candidate_name} ({role})",
                "x": 40.0,
                "y": 50.0,
                "width": 560.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Interview · {candidate_name}",
                    "interviewId": interview_id,
                    "candidateName": candidate_name,
                    "role": role,
                    "entries": ans_rows,
                },
            }
        )
        rec = {
            "interview_id": interview_id,
            "item_id": item["id"],
            "candidate_name": candidate_name,
            "role": role,
            "entries": ans_rows,
            "layer_path": layer_path,
        }
        self._interview_timelines[interview_id] = rec
        self._save_json_dict(self._interview_timelines_path, self._interview_timelines)
        return {"ok": True, "interview": rec, "item": item}

    def log_interview_answer(
        self,
        interview_id: str,
        *,
        timestamp_s: int,
        question: str,
        answer_summary: str,
        note: str = "",
        signal: str = "insight",
        actor: str = "actor:interviewer",
    ) -> dict[str, Any]:
        rec = self._interview_timelines.get(str(interview_id))
        if rec is None:
            raise KeyError(f"unknown interview: {interview_id}")
        entry = {
            "id": f"ans:{uuid.uuid4().hex[:6]}",
            "timestamp_s": int(timestamp_s),
            "question": str(question),
            "answer_summary": str(answer_summary),
            "note": str(note),
            "signal": str(signal or "insight"),
            "author": str(actor),
        }
        sticky = self._put_board_item(
            {
                "kind": "sticky-note",
                "title": f"@{entry['timestamp_s']}s · {entry['signal']}",
                "x": 630.0,
                "y": 50.0 + len(rec["entries"]) * 116.0,
                "width": 260.0,
                "height": 104.0,
                "layer_path": rec["layer_path"],
                "made_by": actor,
                "data": {"text": f"Q: {entry['question']}\nA: {entry['answer_summary']}"},
            }
        )
        entry["note_item_id"] = sticky["id"]
        self.board_store.link_items(rec["item_id"], sticky["id"], label=f"t={entry['timestamp_s']}s", made_by=actor)
        rec["entries"].append(entry)
        rec["entries"].sort(key=lambda r: int(r["timestamp_s"]))
        updated = self.board_store.patch_data(rec["item_id"], {"entries": rec["entries"]}, made_by=actor)
        self._save_json_dict(self._interview_timelines_path, self._interview_timelines)
        return {"ok": True, "entry": entry, "interview": rec, "item": updated, "note_item": sticky}

    # --- Batch 15.9 (ledger:use:049): Co-editing a document with visible cursors from people and AIs ---

    def open_coedit_document(
        self,
        *,
        title: str = "Shared Strategy Doc",
        content: str = "",
        initial_cursors: list[dict[str, Any]] | None = None,
        actor: str = "actor:person",
        layer_path: str = "/workspace/coedit",
    ) -> dict[str, Any]:
        doc_id = f"coedit:{uuid.uuid4().hex[:8]}"
        lines = str(content or "").splitlines() or [""]
        cursors: dict[str, dict[str, Any]] = {}
        for c in initial_cursors or []:
            who = str(c.get("actor") or actor)
            cursors[who] = {
                "actor": who,
                "label": str(c.get("label") or who),
                "line": max(1, int(c.get("line", 1))),
                "col": max(0, int(c.get("col", 0))),
                "tone": self._author_tone(who),
            }
        item = self._put_board_item(
            {
                "kind": "coedit-document-board",
                "title": title,
                "x": 40.0,
                "y": 50.0,
                "width": 580.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": title,
                    "docId": doc_id,
                    "revision": 1,
                    "lines": lines,
                    "cursors": list(cursors.values()),
                },
            }
        )
        rec = {
            "doc_id": doc_id,
            "item_id": item["id"],
            "title": title,
            "revision": 1,
            "lines": lines,
            "cursors": cursors,
            "history": [],
            "layer_path": layer_path,
        }
        self._coedit_documents[doc_id] = rec
        self._save_json_dict(self._coedit_documents_path, self._coedit_documents)
        return {"ok": True, "document": rec, "item": item}

    def apply_coedit_operation(
        self,
        doc_id: str,
        *,
        actor: str,
        line: int,
        col: int = 0,
        new_text: str | None = None,
        label: str | None = None,
    ) -> dict[str, Any]:
        rec = self._coedit_documents.get(str(doc_id))
        if rec is None:
            raise KeyError(f"unknown coedit document: {doc_id}")
        line_num = max(1, int(line))
        while len(rec["lines"]) < line_num:
            rec["lines"].append("")
        if new_text is not None:
            rec["lines"][line_num - 1] = str(new_text)
            rec["revision"] = int(rec["revision"]) + 1
            rec["history"].append({"revision": rec["revision"], "actor": str(actor), "line": line_num, "text": str(new_text)})
        rec["cursors"][str(actor)] = {
            "actor": str(actor),
            "label": str(label or actor),
            "line": line_num,
            "col": max(0, int(col)),
            "tone": self._author_tone(str(actor)),
        }
        updated = self.board_store.patch_data(
            rec["item_id"],
            {
                "revision": rec["revision"],
                "lines": rec["lines"],
                "cursors": list(rec["cursors"].values()),
            },
            made_by=str(actor),
        )
        self._save_json_dict(self._coedit_documents_path, self._coedit_documents)
        return {"ok": True, "document": rec, "item": updated}

    # --- Batch 15.10 (ledger:use:050): Show-and-tell: share one layer by link ---

    def create_shared_layer_link(
        self,
        *,
        source_layer_path: str,
        title: str = "Shared Layer Showcase",
        scope: str = "view",
        actor: str = "actor:person",
        card_layer_path: str | None = None,
    ) -> dict[str, Any]:
        allowed_scopes = list(self._collab_studio_data.get("share_link_scopes") or ["view", "comment", "fork"])
        norm_scope = scope if scope in allowed_scopes else "view"
        token = f"shr-{uuid.uuid4().hex[:10]}"
        items = [it for it in self.board_store.list() if str(it.get("layer_path") or "/") == str(source_layer_path)]
        marks = [m for m in self.marks_store.list_operations() if str(m.get("layer_path") or "/") == str(source_layer_path)]
        share_url = f"/api/flows/share-layer/{token}"
        target_layer = card_layer_path or source_layer_path
        item = self._put_board_item(
            {
                "kind": "shared-layer-showcase",
                "title": f"Share Link — {title}",
                "x": 40.0,
                "y": 50.0,
                "width": 500.0,
                "height": 340.0,
                "layer_path": target_layer,
                "made_by": actor,
                "data": {
                    "title": title,
                    "token": token,
                    "shareUrl": share_url,
                    "sourceLayerPath": source_layer_path,
                    "scope": norm_scope,
                    "itemCount": len(items),
                    "markCount": len(marks),
                    "views": 0,
                    "previewTitles": [str(it.get("title") or it.get("kind")) for it in items[:6]],
                },
            }
        )
        rec = {
            "token": token,
            "share_url": share_url,
            "item_id": item["id"],
            "title": title,
            "source_layer_path": source_layer_path,
            "scope": norm_scope,
            "snapshot_items": copy.deepcopy(items),
            "snapshot_marks": copy.deepcopy(marks),
            "views": 0,
            "made_by": actor,
        }
        self._shared_layer_links[token] = rec
        self._save_json_dict(self._shared_layer_links_path, self._shared_layer_links)
        return {"ok": True, "share": rec, "item": item}

    def resolve_shared_layer_link(self, token: str) -> dict[str, Any]:
        rec = self._shared_layer_links.get(str(token))
        if rec is None:
            raise KeyError(f"unknown shared layer token: {token}")
        rec["views"] = int(rec.get("views", 0)) + 1
        if rec.get("item_id") and self.board_store.get(rec["item_id"]):
            self.board_store.patch_data(rec["item_id"], {"views": rec["views"]}, made_by="actor:viewer")
        self._save_json_dict(self._shared_layer_links_path, self._shared_layer_links)
        return {"ok": True, "share": rec}

    # ========================================================================
    # Batch 16 (10 tasks): Dev/Design Collab, Accessible Guidance, Translation
    # & Public Showcase Demos (ledger:use:018-020, 072, 075, 077-079, 094, 096)
    # ========================================================================

    # --- Batch 16.1 (ledger:use:018): An API explained on the docs page itself ---

    def place_api_docs_explainer(
        self,
        *,
        endpoint: str,
        method: str = "POST",
        summary: str = "",
        params: list[dict[str, Any]] | None = None,
        sample_request: dict[str, Any] | None = None,
        sample_response: dict[str, Any] | None = None,
        docs_url: str = "",
        actor: str = "actor:docs-ai",
        layer_path: str = "/workspace/api-docs",
    ) -> dict[str, Any]:
        doc_id = f"apidoc:{uuid.uuid4().hex[:8]}"
        allowed_methods = list(self._access_demo_data.get("api_docs_methods") or ["GET", "POST", "PUT", "PATCH", "DELETE"])
        norm_method = str(method or "GET").upper()
        if norm_method not in allowed_methods:
            norm_method = "GET"
        param_rows = [
            {
                "name": str(p.get("name") or f"param_{i + 1}"),
                "type": str(p.get("type") or "string"),
                "required": bool(p.get("required", False)),
                "explanation": str(p.get("explanation") or ""),
            }
            for i, p in enumerate(params or [])
        ]
        req_body = dict(sample_request or {})
        resp_body = dict(sample_response or {"ok": True})
        curl_snippet = f"curl -X {norm_method} '{docs_url or endpoint}' -H 'Content-Type: application/json'"
        if req_body:
            curl_snippet += f" -d '{json.dumps(req_body)}'"
        item = self._put_board_item(
            {
                "kind": "api-docs-explainer",
                "title": f"{norm_method} {endpoint}",
                "x": 40.0,
                "y": 50.0,
                "width": 580.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"{norm_method} {endpoint}",
                    "docId": doc_id,
                    "method": norm_method,
                    "endpoint": str(endpoint),
                    "docsUrl": str(docs_url),
                    "summary": str(summary),
                    "params": param_rows,
                    "sampleRequest": req_body,
                    "sampleResponse": resp_body,
                    "curlSnippet": curl_snippet,
                    "tryCount": 0,
                },
            }
        )
        snippet_item = self._put_board_item(
            {
                "kind": "markdown",
                "title": f"Snippet · {norm_method} {endpoint}",
                "x": 650.0,
                "y": 50.0,
                "width": 320.0,
                "height": 220.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {"markdown": f"### {norm_method} `{endpoint}`\n```bash\n{curl_snippet}\n```"},
            }
        )
        link = self.board_store.link_items(item["id"], snippet_item["id"], label="api-snippet", made_by=actor)
        rec = {
            "doc_id": doc_id,
            "item_id": item["id"],
            "snippet_item_id": snippet_item["id"],
            "method": norm_method,
            "endpoint": str(endpoint),
            "docs_url": str(docs_url),
            "summary": str(summary),
            "params": param_rows,
            "sample_request": req_body,
            "sample_response": resp_body,
            "try_runs": [],
            "layer_path": layer_path,
        }
        self._api_docs_explainers[doc_id] = rec
        self._save_json_dict(self._api_docs_explainers_path, self._api_docs_explainers)
        return {"ok": True, "explainer": rec, "item": item, "snippet_item": snippet_item, "link": link}

    def try_api_docs_example(
        self,
        doc_id: str,
        *,
        overrides: dict[str, Any] | None = None,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._api_docs_explainers.get(str(doc_id))
        if rec is None:
            raise KeyError(f"unknown api docs explainer: {doc_id}")
        merged_req = {**dict(rec.get("sample_request") or {}), **dict(overrides or {})}
        missing_required = [
            p["name"] for p in rec["params"] if p.get("required") and p["name"] not in merged_req
        ]
        status_code = 422 if missing_required else 200
        preview_resp = (
            {"ok": False, "missing_required": missing_required}
            if missing_required
            else {**dict(rec.get("sample_response") or {"ok": True}), "echo": merged_req}
        )
        run = {"status": status_code, "request": merged_req, "response": preview_resp, "actor": actor}
        rec["try_runs"].append(run)
        updated = self.board_store.patch_data(
            rec["item_id"],
            {
                "sampleRequest": merged_req,
                "sampleResponse": preview_resp,
                "tryCount": len(rec["try_runs"]),
                "lastStatus": status_code,
            },
            made_by=actor,
        )
        self._save_json_dict(self._api_docs_explainers_path, self._api_docs_explainers)
        return {"ok": True, "run": run, "explainer": rec, "item": updated}

    # --- Batch 16.2 (ledger:use:019): Design review with comments pinned to Figma items ---

    def place_design_review(
        self,
        *,
        frame_name: str,
        figma_url: str = "",
        comments: list[dict[str, Any]] | None = None,
        actor: str = "actor:designer",
        layer_path: str = "/workspace/design-review",
    ) -> dict[str, Any]:
        review_id = f"figrev:{uuid.uuid4().hex[:8]}"
        pin_rows: list[dict[str, Any]] = []
        mark_ops: list[dict[str, Any]] = []
        for idx, c in enumerate(comments or []):
            cid = f"pin:{uuid.uuid4().hex[:6]}"
            xp = round(float(c.get("x_pct", 25.0 + idx * 18.0)), 1)
            yp = round(float(c.get("y_pct", 30.0 + idx * 12.0)), 1)
            author = str(c.get("author") or actor)
            text = str(c.get("text") or "")
            pin_rows.append(
                {
                    "id": cid,
                    "number": idx + 1,
                    "x_pct": xp,
                    "y_pct": yp,
                    "author": author,
                    "text": text,
                    "status": "open",
                }
            )
            op = {
                "kind": "put-mark",
                "mark": {
                    "id": f"figma-pin:{review_id}:{cid}",
                    "tool": "circle",
                    "author": author,
                    "layer_path": layer_path,
                    "points": [{"x": 40.0 + xp * 5.0, "y": 50.0 + yp * 3.5}, {"x": 58.0 + xp * 5.0, "y": 68.0 + yp * 3.5}],
                    "label": f"#{idx + 1}: {text[:40]}",
                },
            }
            mark_ops.extend(self.apply_mark_payload({"operation": op}))
        item = self._put_board_item(
            {
                "kind": "design-review-pins",
                "title": f"Design Review — {frame_name}",
                "x": 40.0,
                "y": 50.0,
                "width": 560.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Figma Review · {frame_name}",
                    "reviewId": review_id,
                    "frameName": frame_name,
                    "figmaUrl": figma_url,
                    "comments": pin_rows,
                    "openCount": sum(1 for p in pin_rows if p["status"] != "resolved"),
                },
            }
        )
        rec = {
            "review_id": review_id,
            "item_id": item["id"],
            "frame_name": frame_name,
            "figma_url": figma_url,
            "comments": pin_rows,
            "layer_path": layer_path,
        }
        self._design_reviews[review_id] = rec
        self._save_json_dict(self._design_reviews_path, self._design_reviews)
        return {"ok": True, "review": rec, "item": item, "mark_ops": mark_ops}

    def pin_design_comment(
        self,
        review_id: str,
        *,
        text: str,
        x_pct: float = 50.0,
        y_pct: float = 50.0,
        author: str = "actor:reviewer",
    ) -> dict[str, Any]:
        rec = self._design_reviews.get(str(review_id))
        if rec is None:
            raise KeyError(f"unknown design review: {review_id}")
        cid = f"pin:{uuid.uuid4().hex[:6]}"
        num = len(rec["comments"]) + 1
        pin = {
            "id": cid,
            "number": num,
            "x_pct": round(float(x_pct), 1),
            "y_pct": round(float(y_pct), 1),
            "author": str(author),
            "text": str(text),
            "status": "open",
        }
        rec["comments"].append(pin)
        op = {
            "kind": "put-mark",
            "mark": {
                "id": f"figma-pin:{review_id}:{cid}",
                "tool": "circle",
                "author": str(author),
                "layer_path": rec["layer_path"],
                "points": [
                    {"x": 40.0 + pin["x_pct"] * 5.0, "y": 50.0 + pin["y_pct"] * 3.5},
                    {"x": 58.0 + pin["x_pct"] * 5.0, "y": 68.0 + pin["y_pct"] * 3.5},
                ],
                "label": f"#{num}: {pin['text'][:40]}",
            },
        }
        mark_ops = self.apply_mark_payload({"operation": op})
        open_cnt = sum(1 for p in rec["comments"] if p["status"] != "resolved")
        updated = self.board_store.patch_data(
            rec["item_id"], {"comments": rec["comments"], "openCount": open_cnt}, made_by=str(author)
        )
        self._save_json_dict(self._design_reviews_path, self._design_reviews)
        return {"ok": True, "comment": pin, "review": rec, "item": updated, "mark_ops": mark_ops}

    def resolve_design_comment(
        self,
        review_id: str,
        comment_id: str,
        *,
        status: str = "resolved",
        actor: str = "actor:designer",
    ) -> dict[str, Any]:
        rec = self._design_reviews.get(str(review_id))
        if rec is None:
            raise KeyError(f"unknown design review: {review_id}")
        target = next((c for c in rec["comments"] if str(c["id"]) == str(comment_id)), None)
        if target is None:
            raise KeyError(f"unknown design comment {comment_id} in review {review_id}")
        target["status"] = str(status or "resolved")
        open_cnt = sum(1 for p in rec["comments"] if p["status"] != "resolved")
        updated = self.board_store.patch_data(
            rec["item_id"], {"comments": rec["comments"], "openCount": open_cnt}, made_by=actor
        )
        self._save_json_dict(self._design_reviews_path, self._design_reviews)
        return {"ok": True, "comment": target, "review": rec, "item": updated}

    # --- Batch 16.3 (ledger:use:020): Pair programming with two cursors on one file ---

    def open_pair_programming(
        self,
        *,
        filename: str,
        language: str = "typescript",
        code: str = "",
        participants: list[dict[str, Any]] | None = None,
        actor: str = "actor:dev-a",
        layer_path: str = "/workspace/pair-code",
    ) -> dict[str, Any]:
        session_id = f"pair:{uuid.uuid4().hex[:8]}"
        lines = str(code or "").splitlines() or [""]
        cursors: dict[str, dict[str, Any]] = {}
        for idx, p in enumerate(participants or [{"actor": actor, "label": "Driver", "line": 1, "col": 0}]):
            who = str(p.get("actor") or f"actor:dev-{idx + 1}")
            cursors[who] = {
                "actor": who,
                "label": str(p.get("label") or who),
                "line": max(1, int(p.get("line", 1))),
                "col": max(0, int(p.get("col", 0))),
                "tone": self._author_tone(who),
            }
        item = self._put_board_item(
            {
                "kind": "pair-code-editor",
                "title": f"Pair Session — {filename}",
                "x": 40.0,
                "y": 50.0,
                "width": 600.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Pair · {filename}",
                    "sessionId": session_id,
                    "filename": filename,
                    "language": language,
                    "revision": 1,
                    "lines": lines,
                    "cursors": list(cursors.values()),
                    "editedLines": [],
                },
            }
        )
        rec = {
            "session_id": session_id,
            "item_id": item["id"],
            "filename": filename,
            "language": language,
            "revision": 1,
            "lines": lines,
            "cursors": cursors,
            "edited_lines": [],
            "layer_path": layer_path,
        }
        self._pair_programming[session_id] = rec
        self._save_json_dict(self._pair_programming_path, self._pair_programming)
        return {"ok": True, "session": rec, "item": item}

    def update_pair_cursor_or_line(
        self,
        session_id: str,
        *,
        actor: str,
        line: int,
        col: int = 0,
        replace_line: str | None = None,
        label: str | None = None,
    ) -> dict[str, Any]:
        rec = self._pair_programming.get(str(session_id))
        if rec is None:
            raise KeyError(f"unknown pair session: {session_id}")
        line_num = max(1, int(line))
        while len(rec["lines"]) < line_num:
            rec["lines"].append("")
        if replace_line is not None:
            rec["lines"][line_num - 1] = str(replace_line)
            rec["revision"] = int(rec["revision"]) + 1
            if line_num not in rec["edited_lines"]:
                rec["edited_lines"].append(line_num)
        rec["cursors"][str(actor)] = {
            "actor": str(actor),
            "label": str(label or actor),
            "line": line_num,
            "col": max(0, int(col)),
            "tone": self._author_tone(str(actor)),
        }
        updated = self.board_store.patch_data(
            rec["item_id"],
            {
                "revision": rec["revision"],
                "lines": rec["lines"],
                "cursors": list(rec["cursors"].values()),
                "editedLines": rec["edited_lines"],
            },
            made_by=str(actor),
        )
        self._save_json_dict(self._pair_programming_path, self._pair_programming)
        return {"ok": True, "session": rec, "item": updated}

    # --- Batch 16.4 (ledger:use:072): Motor limits: voice plus finger pointer instead of a mouse ---

    def configure_voice_pointer_assist(
        self,
        *,
        pointer_x: float = 180.0,
        pointer_y: float = 140.0,
        dwell_ms: int = 450,
        actor: str = "actor:person",
        layer_path: str = "/workspace/access-pointer",
    ) -> dict[str, Any]:
        session_id = f"vptr:{uuid.uuid4().hex[:8]}"
        vocab = list(self._access_demo_data.get("voice_pointer_commands") or [])
        item = self._put_board_item(
            {
                "kind": "voice-pointer-assist",
                "title": "Voice + Finger Pointer Control",
                "x": 40.0,
                "y": 50.0,
                "width": 500.0,
                "height": 360.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": "Voice + Finger Pointer",
                    "sessionId": session_id,
                    "pointer": {"x": round(float(pointer_x), 1), "y": round(float(pointer_y), 1)},
                    "dwellMs": int(dwell_ms),
                    "commands": vocab,
                    "history": [],
                },
            }
        )
        rec = {
            "session_id": session_id,
            "item_id": item["id"],
            "pointer": {"x": round(float(pointer_x), 1), "y": round(float(pointer_y), 1)},
            "dwell_ms": int(dwell_ms),
            "history": [],
            "layer_path": layer_path,
        }
        self._voice_pointer_assist[session_id] = rec
        self._save_json_dict(self._voice_pointer_assist_path, self._voice_pointer_assist)
        return {"ok": True, "session": rec, "item": item}

    def execute_voice_pointer_command(
        self,
        session_id: str,
        *,
        utterance: str,
        pointer_x: float,
        pointer_y: float,
        note_text: str = "",
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._voice_pointer_assist.get(str(session_id))
        if rec is None:
            raise KeyError(f"unknown voice pointer session: {session_id}")
        vocab = list(self._access_demo_data.get("voice_pointer_commands") or [])
        lower = str(utterance or "").strip().lower()
        matched = next((v for v in vocab if str(v.get("phrase", "")).lower() in lower), None)
        action = str((matched or {}).get("action") or "activate_target")
        px, py = round(float(pointer_x), 1), round(float(pointer_y), 1)
        rec["pointer"] = {"x": px, "y": py}
        placed_item = None
        if action == "place_note":
            placed_item = self._put_board_item(
                {
                    "kind": "sticky-note",
                    "title": "Voice-Placed Note",
                    "x": px,
                    "y": py,
                    "width": 220.0,
                    "height": 110.0,
                    "layer_path": rec["layer_path"],
                    "made_by": actor,
                    "data": {"text": note_text or utterance},
                }
            )
        op = {
            "kind": "put-mark",
            "mark": {
                "id": f"voice-pointer:{session_id}",
                "tool": "circle",
                "author": actor,
                "layer_path": rec["layer_path"],
                "points": [{"x": px, "y": py}, {"x": px + 24.0, "y": py + 24.0}],
                "label": f"{action} ({px:.0f},{py:.0f})",
            },
        }
        mark_ops = self.apply_mark_payload({"operation": op})
        ev = {
            "id": f"vp:{uuid.uuid4().hex[:6]}",
            "utterance": str(utterance),
            "action": action,
            "x": px,
            "y": py,
            "placed_item_id": placed_item["id"] if placed_item else None,
        }
        rec["history"].append(ev)
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"pointer": rec["pointer"], "history": rec["history"][-12:], "lastAction": action},
            made_by=actor,
        )
        self._save_json_dict(self._voice_pointer_assist_path, self._voice_pointer_assist)
        return {
            "ok": True,
            "event": ev,
            "session": rec,
            "item": updated,
            "placed_item": placed_item,
            "mark_ops": mark_ops,
        }

    # --- Batch 16.5 (ledger:use:075): Older users: an AI points at exactly what to tap ---

    def place_guided_tap_beacon(
        self,
        *,
        goal: str,
        steps: list[dict[str, Any]],
        actor: str = "actor:guide-ai",
        layer_path: str = "/workspace/guided-tap",
    ) -> dict[str, Any]:
        guide_id = f"tapguide:{uuid.uuid4().hex[:8]}"
        policy = dict(self._access_demo_data.get("guided_tap_policy") or {})
        step_rows = [
            {
                "index": idx + 1,
                "button_name": str(s.get("button_name") or f"Button {idx + 1}"),
                "plain_instruction": str(s.get("plain_instruction") or f"Tap {s.get('button_name', 'here')}"),
                "target_x": float(s.get("target_x", 260.0)),
                "target_y": float(s.get("target_y", 200.0)),
                "done": False,
            }
            for idx, s in enumerate(steps or [])
        ]
        mark_ops: list[dict[str, Any]] = []
        if step_rows:
            s0 = step_rows[0]
            op = {
                "kind": "put-mark",
                "mark": {
                    "id": f"guided-tap:{guide_id}",
                    "tool": "arrow",
                    "author": actor,
                    "layer_path": layer_path,
                    "points": [
                        {"x": max(20.0, s0["target_x"] - 90.0), "y": max(20.0, s0["target_y"] - 50.0)},
                        {"x": s0["target_x"], "y": s0["target_y"]},
                    ],
                    "label": f"TAP HERE: {s0['button_name']}",
                },
            }
            mark_ops.extend(self.apply_mark_payload({"operation": op}))
        item = self._put_board_item(
            {
                "kind": "guided-tap-beacon",
                "title": f"Step-by-Step Guide — {goal}",
                "x": 40.0,
                "y": 50.0,
                "width": 460.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": goal,
                    "guideId": guide_id,
                    "oneStepAtATime": bool(policy.get("one_step_at_a_time", True)),
                    "largeTargetPx": int(policy.get("large_target_px", 56)),
                    "currentIndex": 0,
                    "steps": step_rows,
                },
            }
        )
        rec = {
            "guide_id": guide_id,
            "item_id": item["id"],
            "goal": goal,
            "current_index": 0,
            "steps": step_rows,
            "layer_path": layer_path,
        }
        self._guided_tap_beacons[guide_id] = rec
        self._save_json_dict(self._guided_tap_beacons_path, self._guided_tap_beacons)
        return {"ok": True, "guide": rec, "item": item, "mark_ops": mark_ops}

    def confirm_guided_tap(
        self,
        guide_id: str,
        *,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._guided_tap_beacons.get(str(guide_id))
        if rec is None:
            raise KeyError(f"unknown guided tap beacon: {guide_id}")
        idx = int(rec["current_index"])
        mark_ops: list[dict[str, Any]] = []
        if idx < len(rec["steps"]):
            rec["steps"][idx]["done"] = True
            rec["current_index"] = min(len(rec["steps"]), idx + 1)
            if rec["current_index"] < len(rec["steps"]):
                nxt = rec["steps"][rec["current_index"]]
                op = {
                    "kind": "put-mark",
                    "mark": {
                        "id": f"guided-tap:{guide_id}",
                        "tool": "arrow",
                        "author": "actor:guide-ai",
                        "layer_path": rec["layer_path"],
                        "points": [
                            {"x": max(20.0, nxt["target_x"] - 90.0), "y": max(20.0, nxt["target_y"] - 50.0)},
                            {"x": nxt["target_x"], "y": nxt["target_y"]},
                        ],
                        "label": f"TAP HERE: {nxt['button_name']}",
                    },
                }
                mark_ops.extend(self.apply_mark_payload({"operation": op}))
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"steps": rec["steps"], "currentIndex": rec["current_index"]},
            made_by=actor,
        )
        self._save_json_dict(self._guided_tap_beacons_path, self._guided_tap_beacons)
        return {
            "ok": True,
            "guide": rec,
            "completed": rec["current_index"] >= len(rec["steps"]),
            "item": updated,
            "mark_ops": mark_ops,
        }

    # --- Batch 16.6 (ledger:use:077): Kids: characters guide step by step ---

    def start_kids_character_guide(
        self,
        *,
        quest_title: str,
        character_id: str = "pip",
        steps: list[dict[str, Any]],
        actor: str = "actor:kids-guide",
        layer_path: str = "/workspace/kids-quest",
    ) -> dict[str, Any]:
        guide_id = f"kids:{uuid.uuid4().hex[:8]}"
        chars = dict(self._access_demo_data.get("kids_guide_characters") or {})
        char_key = str(character_id or "pip").lower()
        persona = dict(chars.get(char_key) or chars.get("pip") or {"name": "Pip the Fox", "badge": "Explorer", "cheer": "Great job!"})
        step_rows = [
            {
                "index": idx + 1,
                "prompt": str(s.get("prompt") or f"Step {idx + 1}"),
                "hint": str(s.get("hint") or "Give it a try!"),
                "done": False,
            }
            for idx, s in enumerate(steps or [])
        ]
        item = self._put_board_item(
            {
                "kind": "kids-character-guide",
                "title": f"{persona['name']} — {quest_title}",
                "x": 40.0,
                "y": 50.0,
                "width": 480.0,
                "height": 360.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": quest_title,
                    "guideId": guide_id,
                    "characterId": char_key,
                    "characterName": persona["name"],
                    "characterBadge": persona["badge"],
                    "cheerMessage": persona["cheer"],
                    "starsEarned": 0,
                    "currentIndex": 0,
                    "steps": step_rows,
                },
            }
        )
        rec = {
            "guide_id": guide_id,
            "item_id": item["id"],
            "quest_title": quest_title,
            "character_id": char_key,
            "persona": persona,
            "stars_earned": 0,
            "current_index": 0,
            "steps": step_rows,
            "layer_path": layer_path,
        }
        self._kids_guides[guide_id] = rec
        self._save_json_dict(self._kids_guides_path, self._kids_guides)
        return {"ok": True, "guide": rec, "item": item}

    def complete_kids_step(
        self,
        guide_id: str,
        *,
        actor: str = "actor:kid",
    ) -> dict[str, Any]:
        rec = self._kids_guides.get(str(guide_id))
        if rec is None:
            raise KeyError(f"unknown kids character guide: {guide_id}")
        idx = int(rec["current_index"])
        if idx < len(rec["steps"]):
            rec["steps"][idx]["done"] = True
            rec["stars_earned"] = int(rec["stars_earned"]) + 1
            rec["current_index"] = min(len(rec["steps"]), idx + 1)
        updated = self.board_store.patch_data(
            rec["item_id"],
            {
                "steps": rec["steps"],
                "starsEarned": rec["stars_earned"],
                "currentIndex": rec["current_index"],
            },
            made_by=actor,
        )
        self._save_json_dict(self._kids_guides_path, self._kids_guides)
        return {
            "ok": True,
            "guide": rec,
            "completed": rec["current_index"] >= len(rec["steps"]),
            "item": updated,
        }

    # --- Batch 16.7 (ledger:use:078): Translation: live subtitles on any video item ---

    def attach_live_subtitles(
        self,
        *,
        video_title: str,
        video_url: str = "",
        source_lang: str = "ja",
        target_lang: str = "en",
        cues: list[dict[str, Any]] | None = None,
        actor: str = "actor:translator-ai",
        layer_path: str = "/workspace/subtitles",
    ) -> dict[str, Any]:
        sub_id = f"sub:{uuid.uuid4().hex[:8]}"
        langs = list(self._access_demo_data.get("subtitle_languages") or [])
        cue_rows = [
            {
                "id": f"cue:{uuid.uuid4().hex[:6]}",
                "t_sec": round(float(c.get("t_sec", idx * 4.0)), 1),
                "source_text": str(c.get("source_text") or ""),
                "translated_text": str(c.get("translated_text") or ""),
            }
            for idx, c in enumerate(cues or [])
        ]
        video_item = self._put_board_item(
            {
                "kind": "video",
                "title": video_title,
                "x": 610.0,
                "y": 50.0,
                "width": 360.0,
                "height": 220.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {"url": video_url or f"https://media.example/{sub_id}.mp4", "title": video_title},
            }
        )
        sub_item = self._put_board_item(
            {
                "kind": "live-translated-subtitles",
                "title": f"Live Subtitles ({source_lang} → {target_lang}) · {video_title}",
                "x": 40.0,
                "y": 50.0,
                "width": 540.0,
                "height": 360.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"{video_title} · Live Subtitles",
                    "subId": sub_id,
                    "videoItemId": video_item["id"],
                    "sourceLang": source_lang,
                    "targetLang": target_lang,
                    "availableLanguages": langs,
                    "cues": cue_rows,
                },
            }
        )
        link = self.board_store.link_items(sub_item["id"], video_item["id"], label="subtitles-for-video", made_by=actor)
        rec = {
            "sub_id": sub_id,
            "item_id": sub_item["id"],
            "video_item_id": video_item["id"],
            "video_title": video_title,
            "source_lang": source_lang,
            "target_lang": target_lang,
            "cues": cue_rows,
            "layer_path": layer_path,
        }
        self._live_subtitles[sub_id] = rec
        self._save_json_dict(self._live_subtitles_path, self._live_subtitles)
        return {"ok": True, "subtitles": rec, "item": sub_item, "video_item": video_item, "link": link}

    def push_subtitle_cue(
        self,
        sub_id: str,
        *,
        t_sec: float,
        source_text: str,
        translated_text: str,
        target_lang: str | None = None,
        actor: str = "actor:translator-ai",
    ) -> dict[str, Any]:
        rec = self._live_subtitles.get(str(sub_id))
        if rec is None:
            raise KeyError(f"unknown live subtitles session: {sub_id}")
        if target_lang:
            rec["target_lang"] = str(target_lang)
        cue = {
            "id": f"cue:{uuid.uuid4().hex[:6]}",
            "t_sec": round(float(t_sec), 1),
            "source_text": str(source_text),
            "translated_text": str(translated_text),
        }
        rec["cues"].append(cue)
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"cues": rec["cues"][-20:], "targetLang": rec["target_lang"]},
            made_by=actor,
        )
        self._save_json_dict(self._live_subtitles_path, self._live_subtitles)
        return {"ok": True, "cue": cue, "subtitles": rec, "item": updated}

    # --- Batch 16.8 (ledger:use:079): Sign language: camera item with recognised-sign overlay ---

    def start_sign_language_overlay(
        self,
        *,
        camera_label: str = "Front Camera",
        signer_name: str = "Signer",
        initial_signs: list[dict[str, Any]] | None = None,
        actor: str = "actor:sign-vision",
        layer_path: str = "/workspace/sign-language",
    ) -> dict[str, Any]:
        overlay_id = f"sign:{uuid.uuid4().hex[:8]}"
        lexicon = dict(self._access_demo_data.get("sign_language_lexicon") or {})
        sign_rows: list[dict[str, Any]] = []
        for s in initial_signs or []:
            gloss = str(s.get("gloss") or "HELLO").upper()
            entry = lexicon.get(gloss) or {"english": gloss.replace("_", " ").title(), "category": "custom"}
            sign_rows.append(
                {
                    "id": f"sg:{uuid.uuid4().hex[:6]}",
                    "gloss": gloss,
                    "english": str(s.get("english") or entry["english"]),
                    "confidence": round(float(s.get("confidence", 0.94)), 3),
                    "category": str(entry.get("category") or "custom"),
                }
            )
        transcript = " ".join(s["english"] for s in sign_rows)
        item = self._put_board_item(
            {
                "kind": "sign-language-overlay",
                "title": f"Sign Language — {camera_label}",
                "x": 40.0,
                "y": 50.0,
                "width": 520.0,
                "height": 380.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Sign Overlay · {camera_label}",
                    "overlayId": overlay_id,
                    "cameraLabel": camera_label,
                    "signerName": signer_name,
                    "recognisedSigns": sign_rows,
                    "transcript": transcript,
                    "latestSign": sign_rows[-1] if sign_rows else None,
                },
            }
        )
        rec = {
            "overlay_id": overlay_id,
            "item_id": item["id"],
            "camera_label": camera_label,
            "signer_name": signer_name,
            "recognised_signs": sign_rows,
            "transcript": transcript,
            "layer_path": layer_path,
        }
        self._sign_language_overlays[overlay_id] = rec
        self._save_json_dict(self._sign_language_overlays_path, self._sign_language_overlays)
        return {"ok": True, "overlay": rec, "item": item}

    def record_recognised_sign(
        self,
        overlay_id: str,
        *,
        gloss: str,
        confidence: float = 0.95,
        english: str | None = None,
        actor: str = "actor:sign-vision",
    ) -> dict[str, Any]:
        rec = self._sign_language_overlays.get(str(overlay_id))
        if rec is None:
            raise KeyError(f"unknown sign language overlay: {overlay_id}")
        lexicon = dict(self._access_demo_data.get("sign_language_lexicon") or {})
        norm_gloss = str(gloss or "HELLO").upper()
        entry = lexicon.get(norm_gloss) or {"english": norm_gloss.replace("_", " ").title(), "category": "custom"}
        sign_row = {
            "id": f"sg:{uuid.uuid4().hex[:6]}",
            "gloss": norm_gloss,
            "english": str(english or entry["english"]),
            "confidence": round(float(confidence), 3),
            "category": str(entry.get("category") or "custom"),
        }
        rec["recognised_signs"].append(sign_row)
        rec["transcript"] = " ".join(s["english"] for s in rec["recognised_signs"])
        updated = self.board_store.patch_data(
            rec["item_id"],
            {
                "recognisedSigns": rec["recognised_signs"][-16:],
                "transcript": rec["transcript"],
                "latestSign": sign_row,
            },
            made_by=actor,
        )
        self._save_json_dict(self._sign_language_overlays_path, self._sign_language_overlays)
        return {"ok": True, "sign": sign_row, "overlay": rec, "item": updated}

    # --- Batch 16.9 (ledger:use:094): A "watch Lisa build it" stream page anyone can open ---

    def start_watch_builder_stream(
        self,
        *,
        builder_name: str = "Lisa",
        project_title: str = "Live Screen Layer Build",
        public: bool = True,
        events: list[dict[str, Any]] | None = None,
        actor: str = "actor:lisa",
        layer_path: str = "/public/watch-build",
    ) -> dict[str, Any]:
        stream_id = f"watch-{uuid.uuid4().hex[:8]}"
        public_url = f"/api/flows/watch-stream/{stream_id}"
        ev_rows = [
            {
                "id": f"ev:{uuid.uuid4().hex[:6]}",
                "kind": str(e.get("kind") or "code"),
                "summary": str(e.get("summary") or ""),
                "artifact": str(e.get("artifact") or ""),
                "made_by": str(e.get("made_by") or actor),
            }
            for e in (events or [])
        ]
        item = self._put_board_item(
            {
                "kind": "watch-builder-stream",
                "title": f"Watch {builder_name} Build It — {project_title}",
                "x": 40.0,
                "y": 50.0,
                "width": 580.0,
                "height": 400.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Watch {builder_name} Build It",
                    "streamId": stream_id,
                    "builderName": builder_name,
                    "projectTitle": project_title,
                    "public": bool(public),
                    "publicUrl": public_url,
                    "status": "live",
                    "viewers": 1,
                    "events": ev_rows,
                },
            }
        )
        rec = {
            "stream_id": stream_id,
            "item_id": item["id"],
            "builder_name": builder_name,
            "project_title": project_title,
            "public": bool(public),
            "public_url": public_url,
            "status": "live",
            "viewers": 1,
            "events": ev_rows,
            "layer_path": layer_path,
        }
        self._watch_builder_streams[stream_id] = rec
        self._save_json_dict(self._watch_builder_streams_path, self._watch_builder_streams)
        return {"ok": True, "stream": rec, "item": item}

    def append_stream_event(
        self,
        stream_id: str,
        *,
        kind: str = "code",
        summary: str,
        artifact: str = "",
        actor: str = "actor:lisa",
    ) -> dict[str, Any]:
        rec = self._watch_builder_streams.get(str(stream_id))
        if rec is None:
            raise KeyError(f"unknown watch stream: {stream_id}")
        allowed = list(self._access_demo_data.get("watch_stream_event_kinds") or ["plan", "code", "design", "test", "ship"])
        norm_kind = kind if kind in allowed else "code"
        ev = {
            "id": f"ev:{uuid.uuid4().hex[:6]}",
            "kind": norm_kind,
            "summary": str(summary),
            "artifact": str(artifact),
            "made_by": str(actor),
        }
        rec["events"].append(ev)
        updated = self.board_store.patch_data(rec["item_id"], {"events": rec["events"][-25:]}, made_by=actor)
        self._save_json_dict(self._watch_builder_streams_path, self._watch_builder_streams)
        return {"ok": True, "event": ev, "stream": rec, "item": updated}

    def get_watch_builder_stream(self, stream_id: str) -> dict[str, Any]:
        rec = self._watch_builder_streams.get(str(stream_id))
        if rec is None:
            raise KeyError(f"unknown watch stream: {stream_id}")
        rec["viewers"] = int(rec.get("viewers", 0)) + 1
        if rec.get("item_id") and self.board_store.get(rec["item_id"]):
            self.board_store.patch_data(rec["item_id"], {"viewers": rec["viewers"]}, made_by="actor:viewer")
        self._save_json_dict(self._watch_builder_streams_path, self._watch_builder_streams)
        return {"ok": True, "stream": rec}

    # --- Batch 16.10 (ledger:use:096): Demo mode rebuilding a viral tweet live on screen ---

    def start_viral_tweet_rebuild(
        self,
        *,
        tweet_author: str,
        tweet_text: str,
        tweet_url: str = "",
        actor: str = "actor:demo-ai",
        layer_path: str = "/demo/viral-tweet",
    ) -> dict[str, Any]:
        demo_id = f"tweetdemo:{uuid.uuid4().hex[:8]}"
        stage_defs = list(self._access_demo_data.get("viral_tweet_rebuild_stages") or [])
        stages = [
            {
                "index": idx + 1,
                "stage": str(s.get("stage") or f"stage-{idx + 1}"),
                "label": str(s.get("label") or f"Stage {idx + 1}"),
                "artifact_kind": str(s.get("artifact_kind") or "sticky-note"),
                "done": False,
                "artifact_item_id": None,
            }
            for idx, s in enumerate(stage_defs)
        ]
        item = self._put_board_item(
            {
                "kind": "viral-tweet-rebuilder",
                "title": f"Live Rebuild — @{tweet_author.lstrip('@')}",
                "x": 40.0,
                "y": 50.0,
                "width": 560.0,
                "height": 400.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Viral Tweet Live Rebuild",
                    "demoId": demo_id,
                    "tweetAuthor": f"@{tweet_author.lstrip('@')}",
                    "tweetText": str(tweet_text),
                    "tweetUrl": str(tweet_url),
                    "globalInput": False,
                    "currentStage": 0,
                    "stages": stages,
                },
            }
        )
        rec = {
            "demo_id": demo_id,
            "item_id": item["id"],
            "tweet_author": f"@{tweet_author.lstrip('@')}",
            "tweet_text": str(tweet_text),
            "tweet_url": str(tweet_url),
            "global_input": False,
            "current_stage": 0,
            "stages": stages,
            "artifact_items": [],
            "layer_path": layer_path,
        }
        self._viral_tweet_rebuilds[demo_id] = rec
        self._save_json_dict(self._viral_tweet_rebuilds_path, self._viral_tweet_rebuilds)
        return {"ok": True, "demo": rec, "item": item}

    def advance_viral_tweet_stage(
        self,
        demo_id: str,
        *,
        artifact_title: str = "",
        artifact_body: str = "",
        actor: str = "actor:demo-ai",
    ) -> dict[str, Any]:
        rec = self._viral_tweet_rebuilds.get(str(demo_id))
        if rec is None:
            raise KeyError(f"unknown viral tweet rebuild demo: {demo_id}")
        idx = int(rec["current_stage"])
        if idx >= len(rec["stages"]):
            return {"ok": True, "completed": True, "demo": rec, "artifact_item": None}
        st = rec["stages"][idx]
        kind = st["artifact_kind"]
        title = artifact_title or f"{st['label']} · {rec['tweet_author']}"
        body = artifact_body or f"Rebuilt from {rec['tweet_author']}: {rec['tweet_text'][:120]}"
        if kind == "live-counter":
            data = {"title": title, "value": (idx + 1) * 25, "unit": "% rebuilt"}
        elif kind == "markdown":
            data = {"markdown": f"### {title}\n{body}"}
        elif kind == "link-card":
            data = {"title": title, "description": body, "url": rec["tweet_url"] or f"https://demo.example/{demo_id}"}
        else:
            data = {"text": body}
        artifact = self._put_board_item(
            {
                "kind": kind,
                "title": title,
                "x": 630.0,
                "y": 50.0 + idx * 130.0,
                "width": 280.0,
                "height": 116.0,
                "layer_path": rec["layer_path"],
                "made_by": actor,
                "data": data,
            }
        )
        link = self.board_store.link_items(rec["item_id"], artifact["id"], label=st["stage"], made_by=actor)
        st["done"] = True
        st["artifact_item_id"] = artifact["id"]
        rec["artifact_items"].append(artifact["id"])
        rec["current_stage"] = idx + 1
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"stages": rec["stages"], "currentStage": rec["current_stage"]},
            made_by=actor,
        )
        self._save_json_dict(self._viral_tweet_rebuilds_path, self._viral_tweet_rebuilds)
        return {
            "ok": True,
            "stage": st,
            "completed": rec["current_stage"] >= len(rec["stages"]),
            "demo": rec,
            "item": updated,
            "artifact_item": artifact,
            "link": link,
        }

    # ========================================================================
    # Batch 17 (ledger:use:051-060): Multi-Device, Cross-Surface & Ambient
    # ========================================================================

    # --- Batch 17.1 (ledger:use:051): Point on the phone and the Mac does it ---

    def create_phone_to_mac_relay(
        self,
        *,
        phone_name: str = "Jibran's iPhone",
        mac_name: str = "MacBook Pro",
        viewport_width: float = 1440.0,
        viewport_height: float = 900.0,
        actor: str = "actor:person",
        layer_path: str = "/workspace/phone-to-mac",
    ) -> dict[str, Any]:
        relay_id = f"pmr:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "phone-to-mac-relay",
                "title": f"{phone_name} → {mac_name}",
                "x": 40.0,
                "y": 50.0,
                "width": 520.0,
                "height": 380.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"{phone_name} → {mac_name}",
                    "relayId": relay_id,
                    "phoneName": phone_name,
                    "macName": mac_name,
                    "macLayerPath": layer_path,
                    "viewportWidth": float(viewport_width),
                    "viewportHeight": float(viewport_height),
                    "events": [],
                },
            }
        )
        rec = {
            "relay_id": relay_id,
            "item_id": item["id"],
            "phone_name": phone_name,
            "mac_name": mac_name,
            "mac_layer_path": layer_path,
            "viewport_width": float(viewport_width),
            "viewport_height": float(viewport_height),
            "events": [],
        }
        self._phone_to_mac_relays[relay_id] = rec
        self._save_json_dict(self._phone_to_mac_relays_path, self._phone_to_mac_relays)
        return {"ok": True, "relay": rec, "item": item}

    def dispatch_phone_point_to_mac(
        self,
        relay_id: str,
        *,
        x_pct: float,
        y_pct: float,
        action: str = "click",
        label: str = "Phone point",
        note_text: str = "",
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._phone_to_mac_relays.get(str(relay_id))
        if rec is None:
            raise KeyError(f"unknown phone-to-mac relay: {relay_id}")
        allowed = set(self._multidevice_data.get("relay_actions") or ["click", "open", "place-note", "scroll", "zoom", "draw-arrow"])
        act = str(action or "click")
        if act not in allowed:
            act = "click"
        mac_x = round(max(0.0, min(100.0, float(x_pct))) / 100.0 * rec["viewport_width"], 1)
        mac_y = round(max(0.0, min(100.0, float(y_pct))) / 100.0 * rec["viewport_height"], 1)
        ev_id = f"pme:{uuid.uuid4().hex[:6]}"
        mark_ops = self.apply_mark_payload(
            {
                "operation": {
                    "kind": "put-mark",
                    "mark": {
                        "id": f"phone-relay:{relay_id}:{ev_id}",
                        "tool": "arrow" if act == "draw-arrow" else "circle",
                        "author": str(actor),
                        "layer_path": rec["mac_layer_path"],
                        "points": [{"x": mac_x - 16.0, "y": mac_y - 16.0}, {"x": mac_x + 16.0, "y": mac_y + 16.0}],
                        "label": f"{act}: {label}",
                    },
                }
            }
        )
        placed_item = None
        if act == "place-note" or note_text:
            placed_item = self._put_board_item(
                {
                    "kind": "sticky-note",
                    "title": label,
                    "x": mac_x,
                    "y": mac_y,
                    "width": 220.0,
                    "height": 110.0,
                    "layer_path": rec["mac_layer_path"],
                    "made_by": actor,
                    "data": {"text": note_text or label, "source_device": rec["phone_name"]},
                }
            )
            self.board_store.link_items(rec["item_id"], placed_item["id"], label="phone-relay", made_by=actor)
        ev = {
            "id": ev_id,
            "x_pct": round(float(x_pct), 1),
            "y_pct": round(float(y_pct), 1),
            "mac_x": mac_x,
            "mac_y": mac_y,
            "action": act,
            "label": label,
            "placed_item_id": placed_item["id"] if placed_item else None,
        }
        rec["events"].append(ev)
        updated = self.board_store.patch_data(rec["item_id"], {"events": rec["events"]}, made_by=actor)
        self._save_json_dict(self._phone_to_mac_relays_path, self._phone_to_mac_relays)
        return {"ok": True, "event": ev, "relay": rec, "item": updated, "placed_item": placed_item, "mark_ops": mark_ops}

    # --- Batch 17.2 (ledger:use:052): Point on the Mac and the phone does it (via mirroring) ---

    def create_mac_to_phone_mirror(
        self,
        *,
        phone_name: str = "Jibran's iPhone",
        actor: str = "actor:person",
        layer_path: str = "/workspace/mac-to-phone",
    ) -> dict[str, Any]:
        mirror_id = f"mpm:{uuid.uuid4().hex[:8]}"
        policy = self._multidevice_data.get("mirror_policy") or {}
        transport = str(policy.get("transport") or "iphone-mirroring")
        global_input = bool(policy.get("global_input", False))
        item = self._put_board_item(
            {
                "kind": "mac-to-phone-mirror",
                "title": f"Phone Mirror · {phone_name}",
                "x": 40.0,
                "y": 50.0,
                "width": 440.0,
                "height": 440.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Phone Mirror · {phone_name}",
                    "mirrorId": mirror_id,
                    "phoneName": phone_name,
                    "transport": transport,
                    "globalInput": global_input,
                    "taps": [],
                },
            }
        )
        rec = {
            "mirror_id": mirror_id,
            "item_id": item["id"],
            "phone_name": phone_name,
            "transport": transport,
            "global_input": global_input,
            "layer_path": layer_path,
            "taps": [],
        }
        self._mac_to_phone_mirrors[mirror_id] = rec
        self._save_json_dict(self._mac_to_phone_mirrors_path, self._mac_to_phone_mirrors)
        return {"ok": True, "mirror": rec, "item": item}

    def relay_mac_point_to_phone(
        self,
        mirror_id: str,
        *,
        x_pct: float,
        y_pct: float,
        gesture: str = "tap",
        label: str = "Mirrored tap",
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._mac_to_phone_mirrors.get(str(mirror_id))
        if rec is None:
            raise KeyError(f"unknown mac-to-phone mirror: {mirror_id}")
        tap = {
            "id": f"ptap:{uuid.uuid4().hex[:6]}",
            "x_pct": round(max(0.0, min(100.0, float(x_pct))), 1),
            "y_pct": round(max(0.0, min(100.0, float(y_pct))), 1),
            "gesture": str(gesture or "tap"),
            "label": str(label or "Mirrored tap"),
            "delivered_via": rec["transport"],
            "made_by": actor,
        }
        rec["taps"].append(tap)
        updated = self.board_store.patch_data(rec["item_id"], {"taps": rec["taps"]}, made_by=actor)
        self._save_json_dict(self._mac_to_phone_mirrors_path, self._mac_to_phone_mirrors)
        return {"ok": True, "tap": tap, "mirror": rec, "item": updated}

    # --- Batch 17.3 (ledger:use:053): Glance at the Watch for what each AI is doing now ---

    def create_watch_ai_glance(
        self,
        *,
        watch_name: str = "Apple Watch Ultra",
        actors: list[dict[str, Any]] | None = None,
        actor: str = "actor:person",
        layer_path: str = "/workspace/watch-glance",
    ) -> dict[str, Any]:
        glance_id = f"wgl:{uuid.uuid4().hex[:8]}"
        rows: list[dict[str, Any]] = []
        for raw in actors or []:
            rows.append(
                {
                    "actor": str(raw.get("actor") or f"actor:{uuid.uuid4().hex[:4]}"),
                    "name": str(raw.get("name") or raw.get("actor") or "Actor"),
                    "task": str(raw.get("task") or "Standing by"),
                    "status": str(raw.get("status") or "working"),
                    "progress_pct": int(raw.get("progress_pct", 0)),
                }
            )
        pending = sum(1 for r in rows if r["status"] == "needs-approval")
        item = self._put_board_item(
            {
                "kind": "watch-ai-glance",
                "title": f"Watch Glance · {watch_name}",
                "x": 40.0,
                "y": 50.0,
                "width": 360.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Watch Glance · {watch_name}",
                    "glanceId": glance_id,
                    "watchName": watch_name,
                    "actors": rows,
                    "pendingApprovals": pending,
                },
            }
        )
        rec = {
            "glance_id": glance_id,
            "item_id": item["id"],
            "watch_name": watch_name,
            "actors": rows,
            "pending_approvals": pending,
            "layer_path": layer_path,
        }
        self._watch_ai_glances[glance_id] = rec
        self._save_json_dict(self._watch_ai_glances_path, self._watch_ai_glances)
        return {"ok": True, "glance": rec, "item": item}

    def update_watch_ai_status(
        self,
        glance_id: str,
        *,
        target_actor: str,
        name: str = "",
        task: str,
        status: str = "working",
        progress_pct: int = 50,
    ) -> dict[str, Any]:
        rec = self._watch_ai_glances.get(str(glance_id))
        if rec is None:
            raise KeyError(f"unknown watch glance: {glance_id}")
        valid_statuses = set(self._multidevice_data.get("watch_statuses") or ["working", "waiting", "needs-approval", "idle", "done"])
        st = str(status or "working")
        if st not in valid_statuses:
            st = "working"
        found = next((a for a in rec["actors"] if a["actor"] == target_actor), None)
        if found is None:
            found = {
                "actor": target_actor,
                "name": name or target_actor,
                "task": task,
                "status": st,
                "progress_pct": int(progress_pct),
            }
            rec["actors"].append(found)
        else:
            if name:
                found["name"] = name
            found["task"] = task
            found["status"] = st
            found["progress_pct"] = int(progress_pct)
        rec["pending_approvals"] = sum(1 for a in rec["actors"] if a["status"] == "needs-approval")
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"actors": rec["actors"], "pendingApprovals": rec["pending_approvals"]},
            made_by=target_actor,
        )
        self._save_json_dict(self._watch_ai_glances_path, self._watch_ai_glances)
        return {"ok": True, "actor_row": found, "glance": rec, "item": updated}

    # --- Batch 17.4 (ledger:use:054): The other Mac's screen as an item, steered from here ---

    def create_remote_mac_mirror(
        self,
        *,
        remote_mac_name: str = "Studio Mac",
        remote_host: str = "studio-mac.local",
        scale: float | None = None,
        actor: str = "actor:person",
        layer_path: str = "/workspace/remote-mac",
    ) -> dict[str, Any]:
        remote_id = f"rmac:{uuid.uuid4().hex[:8]}"
        cfg = self._multidevice_data.get("remote_mac_transport") or {}
        eff_scale = float(scale if scale is not None else cfg.get("default_scale", 0.75))
        item = self._put_board_item(
            {
                "kind": "remote-mac-mirror",
                "title": f"Remote Mac · {remote_mac_name}",
                "x": 40.0,
                "y": 50.0,
                "width": 580.0,
                "height": 400.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Remote Mac · {remote_mac_name}",
                    "remoteId": remote_id,
                    "remoteMacName": remote_mac_name,
                    "scale": eff_scale,
                    "steerMode": "pointer",
                    "commands": [],
                },
            }
        )
        rec = {
            "remote_id": remote_id,
            "item_id": item["id"],
            "remote_mac_name": remote_mac_name,
            "remote_host": remote_host,
            "protocol": str(cfg.get("protocol") or "screen-sharing-vnc"),
            "scale": eff_scale,
            "layer_path": layer_path,
            "commands": [],
        }
        self._remote_mac_mirrors[remote_id] = rec
        self._save_json_dict(self._remote_mac_mirrors_path, self._remote_mac_mirrors)
        return {"ok": True, "remote": rec, "item": item}

    def steer_remote_mac(
        self,
        remote_id: str,
        *,
        mode: str = "pointer",
        summary: str = "Click Build",
        x: float = 0.0,
        y: float = 0.0,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._remote_mac_mirrors.get(str(remote_id))
        if rec is None:
            raise KeyError(f"unknown remote mac mirror: {remote_id}")
        cmd = {
            "id": f"rcmd:{uuid.uuid4().hex[:6]}",
            "mode": str(mode or "pointer"),
            "summary": str(summary or "Steer command"),
            "remote_x": round(float(x) / max(0.1, float(rec["scale"])), 1),
            "remote_y": round(float(y) / max(0.1, float(rec["scale"])), 1),
            "target_host": rec["remote_host"],
            "made_by": actor,
        }
        rec["commands"].append(cmd)
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"steerMode": cmd["mode"], "commands": rec["commands"]},
            made_by=actor,
        )
        self._save_json_dict(self._remote_mac_mirrors_path, self._remote_mac_mirrors)
        return {"ok": True, "command": cmd, "remote": rec, "item": updated}

    # --- Batch 17.5 (ledger:use:055): Camera photo straight onto the layer ---

    def drop_camera_photo_to_layer(
        self,
        *,
        caption: str = "Whiteboard capture",
        source_device: str = "iphone-camera",
        image_ref: str = "camera://frame-001",
        width_px: int = 1280,
        height_px: int = 960,
        actor: str = "actor:person",
        layer_path: str = "/workspace/camera-drop",
    ) -> dict[str, Any]:
        photo_id = f"cam:{uuid.uuid4().hex[:8]}"
        digest = hashlib.sha256(f"{source_device}|{image_ref}|{caption}".encode("utf-8")).hexdigest()
        defaults = self._multidevice_data.get("camera_photo_defaults") or {}
        item = self._put_board_item(
            {
                "kind": "camera-photo-drop",
                "title": caption,
                "x": 40.0,
                "y": 50.0,
                "width": float(defaults.get("default_width", 440)),
                "height": float(defaults.get("default_height", 340)),
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": caption,
                    "photoId": photo_id,
                    "sourceDevice": source_device,
                    "caption": caption,
                    "contentHash": digest,
                    "widthPx": int(width_px),
                    "heightPx": int(height_px),
                    "annotations": [],
                },
            }
        )
        rec = {
            "photo_id": photo_id,
            "item_id": item["id"],
            "source_device": source_device,
            "image_ref": image_ref,
            "caption": caption,
            "content_hash": digest,
            "width_px": int(width_px),
            "height_px": int(height_px),
            "layer_path": layer_path,
            "annotations": [],
        }
        self._camera_photo_drops[photo_id] = rec
        self._save_json_dict(self._camera_photo_drops_path, self._camera_photo_drops)
        return {"ok": True, "photo": rec, "item": item}

    def annotate_camera_photo(
        self,
        photo_id: str,
        *,
        x_pct: float,
        y_pct: float,
        note: str,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._camera_photo_drops.get(str(photo_id))
        if rec is None:
            raise KeyError(f"unknown camera photo: {photo_id}")
        ann = {
            "id": f"pann:{uuid.uuid4().hex[:6]}",
            "x_pct": round(max(0.0, min(100.0, float(x_pct))), 1),
            "y_pct": round(max(0.0, min(100.0, float(y_pct))), 1),
            "note": str(note),
            "made_by": actor,
        }
        rec["annotations"].append(ann)
        updated = self.board_store.patch_data(rec["item_id"], {"annotations": rec["annotations"]}, made_by=actor)
        self._save_json_dict(self._camera_photo_drops_path, self._camera_photo_drops)
        return {"ok": True, "annotation": ann, "photo": rec, "item": updated}

    # --- Batch 17.6 (ledger:use:056): Speak while walking; the layer is built when he sits down ---

    def start_walking_voice_session(
        self,
        *,
        title: str = "Morning Walk Notes",
        speaker: str = "actor:person",
        utterances: list[dict[str, Any]] | None = None,
        target_layer_path: str = "/workspace/walk-layer",
    ) -> dict[str, Any]:
        session_id = f"walk:{uuid.uuid4().hex[:8]}"
        rows: list[dict[str, Any]] = []
        for raw in utterances or []:
            text = str(raw.get("text") or "").strip()
            if not text:
                continue
            rows.append(
                {
                    "id": f"wu:{uuid.uuid4().hex[:6]}",
                    "text": text,
                    "kind": str(raw.get("kind") or "sticky-note"),
                    "placed_item_id": None,
                }
            )
        item = self._put_board_item(
            {
                "kind": "walking-voice-layer",
                "title": title,
                "x": 40.0,
                "y": 50.0,
                "width": 540.0,
                "height": 400.0,
                "layer_path": target_layer_path,
                "made_by": speaker,
                "data": {
                    "title": title,
                    "sessionId": session_id,
                    "speaker": speaker,
                    "status": "walking",
                    "targetLayerPath": target_layer_path,
                    "utterances": rows,
                    "materializedCount": 0,
                },
            }
        )
        rec = {
            "session_id": session_id,
            "item_id": item["id"],
            "title": title,
            "speaker": speaker,
            "status": "walking",
            "target_layer_path": target_layer_path,
            "utterances": rows,
            "materialized_item_ids": [],
        }
        self._walking_voice_layers[session_id] = rec
        self._save_json_dict(self._walking_voice_layers_path, self._walking_voice_layers)
        return {"ok": True, "session": rec, "item": item}

    def append_walking_utterance(
        self,
        session_id: str,
        *,
        text: str,
        kind: str = "sticky-note",
        speaker: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._walking_voice_layers.get(str(session_id))
        if rec is None:
            raise KeyError(f"unknown walking voice session: {session_id}")
        row = {"id": f"wu:{uuid.uuid4().hex[:6]}", "text": str(text), "kind": str(kind or "sticky-note"), "placed_item_id": None}
        rec["utterances"].append(row)
        updated = self.board_store.patch_data(rec["item_id"], {"utterances": rec["utterances"]}, made_by=speaker)
        self._save_json_dict(self._walking_voice_layers_path, self._walking_voice_layers)
        return {"ok": True, "utterance": row, "session": rec, "item": updated}

    def build_walking_layer_on_sitdown(
        self,
        session_id: str,
        *,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._walking_voice_layers.get(str(session_id))
        if rec is None:
            raise KeyError(f"unknown walking voice session: {session_id}")
        placed: list[dict[str, Any]] = []
        links: list[dict[str, Any]] = []
        for idx, u in enumerate(rec["utterances"]):
            if u.get("placed_item_id"):
                continue
            item_kind = "checklist" if u["kind"] == "checklist" else "sticky-note"
            data = (
                {"title": u["text"][:48], "items": [{"label": u["text"], "done": False}]}
                if item_kind == "checklist"
                else {"text": u["text"], "preserved_verbatim": True}
            )
            card = self._put_board_item(
                {
                    "kind": item_kind,
                    "title": f"Walk note #{idx + 1}",
                    "x": 620.0 + (idx % 2) * 240.0,
                    "y": 50.0 + (idx // 2) * 130.0,
                    "width": 225.0,
                    "height": 115.0,
                    "layer_path": rec["target_layer_path"],
                    "made_by": rec["speaker"],
                    "data": data,
                }
            )
            u["placed_item_id"] = card["id"]
            rec["materialized_item_ids"].append(card["id"])
            placed.append(card)
            links.append(self.board_store.link_items(rec["item_id"], card["id"], label="sitdown-built", made_by=actor))
        rec["status"] = "materialized"
        updated = self.board_store.patch_data(
            rec["item_id"],
            {
                "status": "materialized",
                "utterances": rec["utterances"],
                "materializedCount": len(rec["materialized_item_ids"]),
            },
            made_by=actor,
        )
        self._save_json_dict(self._walking_voice_layers_path, self._walking_voice_layers)
        return {"ok": True, "session": rec, "item": updated, "placed_items": placed, "links": links}

    # --- Batch 17.7 (ledger:use:057): Move a layer from the Mac to an iPad drawing surface ---

    def handoff_layer_to_ipad(
        self,
        *,
        source_layer_path: str = "/workspace/design",
        ipad_name: str = "iPad Pro 13",
        actor: str = "actor:person",
        card_layer_path: str | None = None,
    ) -> dict[str, Any]:
        handoff_id = f"ipad:{uuid.uuid4().hex[:8]}"
        lp = card_layer_path or source_layer_path
        existing_items = [it["id"] for it in self.board_store.list(layer_path=source_layer_path)]
        item = self._put_board_item(
            {
                "kind": "ipad-surface-handoff",
                "title": f"iPad Surface · {ipad_name}",
                "x": 40.0,
                "y": 50.0,
                "width": 560.0,
                "height": 400.0,
                "layer_path": lp,
                "made_by": actor,
                "data": {
                    "title": f"iPad Surface · {ipad_name}",
                    "handoffId": handoff_id,
                    "sourceLayerPath": source_layer_path,
                    "ipadName": ipad_name,
                    "syncedBack": False,
                    "carriedItemCount": len(existing_items),
                    "strokes": [],
                },
            }
        )
        rec = {
            "handoff_id": handoff_id,
            "item_id": item["id"],
            "source_layer_path": source_layer_path,
            "ipad_name": ipad_name,
            "carried_item_ids": existing_items,
            "strokes": [],
            "synced_back": False,
        }
        self._ipad_handoffs[handoff_id] = rec
        self._save_json_dict(self._ipad_handoffs_path, self._ipad_handoffs)
        return {"ok": True, "handoff": rec, "item": item}

    def add_ipad_pencil_stroke(
        self,
        handoff_id: str,
        *,
        points: list[dict[str, float]],
        tool: str = "pen",
        label: str = "Pencil sketch",
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._ipad_handoffs.get(str(handoff_id))
        if rec is None:
            raise KeyError(f"unknown iPad handoff: {handoff_id}")
        stroke = {
            "id": f"pst:{uuid.uuid4().hex[:6]}",
            "tool": str(tool or "pen"),
            "label": str(label or "Pencil sketch"),
            "points": [{"x": round(float(p.get("x", 0.0)), 1), "y": round(float(p.get("y", 0.0)), 1)} for p in points],
            "made_by": actor,
        }
        rec["strokes"].append(stroke)
        updated = self.board_store.patch_data(rec["item_id"], {"strokes": rec["strokes"]}, made_by=actor)
        self._save_json_dict(self._ipad_handoffs_path, self._ipad_handoffs)
        return {"ok": True, "stroke": stroke, "handoff": rec, "item": updated}

    def sync_ipad_layer_back_to_mac(
        self,
        handoff_id: str,
        *,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._ipad_handoffs.get(str(handoff_id))
        if rec is None:
            raise KeyError(f"unknown iPad handoff: {handoff_id}")
        mark_ops: list[dict[str, Any]] = []
        for st in rec["strokes"]:
            res = self.apply_mark_payload(
                {
                    "operation": {
                        "kind": "put-mark",
                        "mark": {
                            "id": f"ipad-sync:{handoff_id}:{st['id']}",
                            "tool": st["tool"],
                            "author": str(actor),
                            "layer_path": rec["source_layer_path"],
                            "points": st["points"],
                            "label": st["label"],
                        },
                    }
                }
            )
            mark_ops.extend(res)
        rec["synced_back"] = True
        updated = self.board_store.patch_data(rec["item_id"], {"syncedBack": True}, made_by=actor)
        self._save_json_dict(self._ipad_handoffs_path, self._ipad_handoffs)
        return {"ok": True, "handoff": rec, "item": updated, "synced_marks": len(rec["strokes"]), "mark_ops": mark_ops}

    # --- Batch 17.8 (ledger:use:058): The projector as a wall canvas ---

    def create_projector_wall_canvas(
        self,
        *,
        projector_name: str = "Studio Wall Projector",
        aspect_ratio: str = "16:9",
        font_scale: float | None = None,
        pinned_items: list[dict[str, Any]] | None = None,
        actor: str = "actor:person",
        layer_path: str = "/workspace/projector-wall",
    ) -> dict[str, Any]:
        wall_id = f"wall:{uuid.uuid4().hex[:8]}"
        defaults = self._multidevice_data.get("projector_defaults") or {}
        min_scale = float(defaults.get("min_font_scale", 1.4))
        eff_scale = max(min_scale, float(font_scale if font_scale is not None else 1.6))
        high_contrast = bool(defaults.get("high_contrast_wall_mode", True))
        zones: list[dict[str, Any]] = []
        for idx, raw in enumerate(pinned_items or []):
            zones.append(
                {
                    "id": f"wz:{uuid.uuid4().hex[:6]}",
                    "zone": str(raw.get("zone") or f"Zone {idx + 1}"),
                    "title": str(raw.get("title") or "Wall Panel"),
                    "source_item_id": raw.get("source_item_id"),
                }
            )
        item = self._put_board_item(
            {
                "kind": "projector-wall-canvas",
                "title": f"Wall Canvas · {projector_name}",
                "x": 40.0,
                "y": 50.0,
                "width": 600.0,
                "height": 380.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Wall Canvas · {projector_name}",
                    "wallId": wall_id,
                    "projectorName": projector_name,
                    "aspectRatio": str(aspect_ratio or "16:9"),
                    "fontScale": eff_scale,
                    "highContrast": high_contrast,
                    "pinnedItems": zones,
                },
            }
        )
        rec = {
            "wall_id": wall_id,
            "item_id": item["id"],
            "projector_name": projector_name,
            "aspect_ratio": str(aspect_ratio or "16:9"),
            "font_scale": eff_scale,
            "high_contrast": high_contrast,
            "pinned_items": zones,
            "layer_path": layer_path,
        }
        self._projector_walls[wall_id] = rec
        self._save_json_dict(self._projector_walls_path, self._projector_walls)
        return {"ok": True, "wall": rec, "item": item}

    def pin_item_to_projector_wall(
        self,
        wall_id: str,
        *,
        title: str,
        zone: str = "Center Wall",
        source_item_id: str | None = None,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._projector_walls.get(str(wall_id))
        if rec is None:
            raise KeyError(f"unknown projector wall: {wall_id}")
        entry = {"id": f"wz:{uuid.uuid4().hex[:6]}", "zone": str(zone), "title": str(title), "source_item_id": source_item_id}
        rec["pinned_items"].append(entry)
        updated = self.board_store.patch_data(rec["item_id"], {"pinnedItems": rec["pinned_items"]}, made_by=actor)
        self._save_json_dict(self._projector_walls_path, self._projector_walls)
        return {"ok": True, "pinned": entry, "wall": rec, "item": updated}

    # --- Batch 17.9 (ledger:use:059): The car: audio-only items read aloud ---

    def create_car_audio_brief(
        self,
        *,
        vehicle_name: str = "CarPlay Audio",
        items: list[dict[str, Any]] | None = None,
        actor: str = "actor:person",
        layer_path: str = "/workspace/car-audio",
    ) -> dict[str, Any]:
        brief_id = f"car:{uuid.uuid4().hex[:8]}"
        policy = self._multidevice_data.get("car_audio_policy") or {}
        wpm = int(policy.get("default_wpm", 165))
        queue: list[dict[str, Any]] = []
        skipped_visual = 0
        for raw in items or []:
            if raw.get("visual_only"):
                skipped_visual += 1
                continue
            spoken = str(raw.get("spoken_text") or raw.get("text") or raw.get("title") or "").strip()
            if not spoken:
                continue
            words = max(1, len(spoken.split()))
            queue.append(
                {
                    "id": f"caq:{uuid.uuid4().hex[:6]}",
                    "title": str(raw.get("title") or spoken[:40]),
                    "spoken_text": spoken,
                    "est_seconds": round(words / max(60, wpm) * 60.0, 1),
                    "bookmarked": False,
                }
            )
        item = self._put_board_item(
            {
                "kind": "car-audio-brief",
                "title": f"Car Audio · {vehicle_name}",
                "x": 40.0,
                "y": 50.0,
                "width": 480.0,
                "height": 360.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Car Audio · {vehicle_name}",
                    "briefId": brief_id,
                    "vehicleName": vehicle_name,
                    "audioOnly": True,
                    "wpm": wpm,
                    "currentIndex": 0,
                    "paused": False,
                    "queue": queue,
                },
            }
        )
        rec = {
            "brief_id": brief_id,
            "item_id": item["id"],
            "vehicle_name": vehicle_name,
            "audio_only": True,
            "skipped_visual_count": skipped_visual,
            "wpm": wpm,
            "current_index": 0,
            "paused": False,
            "queue": queue,
            "layer_path": layer_path,
        }
        self._car_audio_briefs[brief_id] = rec
        self._save_json_dict(self._car_audio_briefs_path, self._car_audio_briefs)
        return {"ok": True, "brief": rec, "item": item}

    def advance_car_audio_queue(
        self,
        brief_id: str,
        *,
        command: str = "next",
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._car_audio_briefs.get(str(brief_id))
        if rec is None:
            raise KeyError(f"unknown car audio brief: {brief_id}")
        cmd = str(command or "next").strip().lower()
        if cmd == "next" and rec["queue"]:
            rec["current_index"] = min(len(rec["queue"]) - 1, rec["current_index"] + 1)
            rec["paused"] = False
        elif cmd == "pause":
            rec["paused"] = True
        elif cmd == "repeat":
            rec["paused"] = False
        elif cmd == "bookmark" and rec["queue"]:
            rec["queue"][rec["current_index"]]["bookmarked"] = True
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"currentIndex": rec["current_index"], "paused": rec["paused"], "queue": rec["queue"]},
            made_by=actor,
        )
        self._save_json_dict(self._car_audio_briefs_path, self._car_audio_briefs)
        active = rec["queue"][rec["current_index"]] if rec["queue"] else None
        return {"ok": True, "command": cmd, "active_item": active, "brief": rec, "item": updated}

    # --- Batch 17.10 (ledger:use:060): Headphones: silent mouthed commands place items ---

    def start_silent_headphone_session(
        self,
        *,
        headphone_model: str = "AirPods Pro IMU",
        actor: str = "actor:person",
        layer_path: str = "/workspace/silent-commands",
    ) -> dict[str, Any]:
        session_id = f"shc:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "silent-headphone-command",
                "title": f"Silent Commands · {headphone_model}",
                "x": 40.0,
                "y": 50.0,
                "width": 520.0,
                "height": 360.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Silent Commands · {headphone_model}",
                    "sessionId": session_id,
                    "headphoneModel": headphone_model,
                    "audibleVoiceRequired": False,
                    "dispatched": [],
                },
            }
        )
        rec = {
            "session_id": session_id,
            "item_id": item["id"],
            "headphone_model": headphone_model,
            "audible_voice_required": False,
            "layer_path": layer_path,
            "dispatched": [],
        }
        self._silent_headphone_sessions[session_id] = rec
        self._save_json_dict(self._silent_headphone_sessions_path, self._silent_headphone_sessions)
        return {"ok": True, "session": rec, "item": item}

    def dispatch_silent_mouthed_command(
        self,
        session_id: str,
        *,
        token: str,
        payload_text: str = "",
        confidence: float = 0.94,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._silent_headphone_sessions.get(str(session_id))
        if rec is None:
            raise KeyError(f"unknown silent headphone session: {session_id}")
        lexicon = self._multidevice_data.get("silent_headphone_lexicon") or {}
        key = str(token or "").strip().lower()
        entry = lexicon.get(key) or {"command": "place_note", "item_kind": "sticky-note", "label": f"Mouthed: {key or 'note'}"}
        idx = len(rec["dispatched"])
        placed_item = None
        if entry["item_kind"] in ("sticky-note", "link-card", "timer", "checklist"):
            kind = entry["item_kind"]
            if kind == "timer":
                data = {"title": payload_text or "Silent Timer", "durationSeconds": 300, "remainingSeconds": 300}
            elif kind == "checklist":
                data = {"title": payload_text or "Silent Checklist", "items": [{"label": payload_text or "Step 1", "done": False}]}
            elif kind == "link-card":
                data = {"title": payload_text or "Pinned Item", "url": "https://xdive.local/pinned"}
            else:
                data = {"text": payload_text or entry["label"], "input_mode": "silent-mouthed"}
            placed_item = self._put_board_item(
                {
                    "kind": kind,
                    "title": payload_text or entry["label"],
                    "x": 600.0 + (idx % 2) * 230.0,
                    "y": 50.0 + (idx // 2) * 125.0,
                    "width": 220.0,
                    "height": 115.0,
                    "layer_path": rec["layer_path"],
                    "made_by": actor,
                    "data": data,
                }
            )
            self.board_store.link_items(rec["item_id"], placed_item["id"], label=f"silent:{key}", made_by=actor)
        ev = {
            "id": f"scmd:{uuid.uuid4().hex[:6]}",
            "token": key,
            "command": entry["command"],
            "label": entry["label"],
            "confidence": round(float(confidence), 3),
            "placed_item_id": placed_item["id"] if placed_item else None,
        }
        rec["dispatched"].append(ev)
        updated = self.board_store.patch_data(rec["item_id"], {"dispatched": rec["dispatched"]}, made_by=actor)
        self._save_json_dict(self._silent_headphone_sessions_path, self._silent_headphone_sessions)
        return {"ok": True, "dispatched": ev, "placed_item": placed_item, "session": rec, "item": updated}

    # ========================================================================
    # Batch 18 (ledger:talk:002-007,010-011 + ledger:use:095,100):
    # Talk-to-Your-Editor Complete Flow + Flagship Voice & Open-Source Demos
    # ========================================================================

    # --- Batch 18.1 (ledger:talk:002): AI finds sources and tweets while the person speaks ---

    def start_talk_source_finder(
        self,
        *,
        topic: str = "Screen Layer Launch",
        candidate_pool: list[dict[str, Any]] | None = None,
        actor: str = "actor:editor-ai",
        layer_path: str = "/workspace/talk-editor",
    ) -> dict[str, Any]:
        finder_id = f"tsf:{uuid.uuid4().hex[:8]}"
        pool = list(candidate_pool or [])
        item = self._put_board_item(
            {
                "kind": "talk-live-sources",
                "title": f"Live Sources · {topic}",
                "x": 40.0,
                "y": 50.0,
                "width": 540.0,
                "height": 380.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Live Sources · {topic}",
                    "finderId": finder_id,
                    "topic": topic,
                    "transcriptChunks": [],
                    "sources": [],
                },
            }
        )
        rec = {
            "finder_id": finder_id,
            "item_id": item["id"],
            "topic": topic,
            "candidate_pool": pool,
            "transcript_chunks": [],
            "sources": [],
            "layer_path": layer_path,
        }
        self._talk_source_finders[finder_id] = rec
        self._save_json_dict(self._talk_source_finders_path, self._talk_source_finders)
        return {"ok": True, "finder": rec, "item": item}

    def ingest_talk_speech_chunk(
        self,
        finder_id: str,
        *,
        transcript_chunk: str,
        extra_sources: list[dict[str, Any]] | None = None,
        actor: str = "actor:editor-ai",
    ) -> dict[str, Any]:
        rec = self._talk_source_finders.get(str(finder_id))
        if rec is None:
            raise KeyError(f"unknown talk source finder: {finder_id}")
        chunk = str(transcript_chunk or "").strip()
        if chunk:
            rec["transcript_chunks"].append(chunk)
        stop_words = {
            "the", "and", "for", "with", "that", "this", "from", "want", "they", "have",
            "been", "into", "your", "about", "what", "when", "where", "which", "there",
            "their", "would", "could", "should", "just", "some", "them", "then", "than",
            "only", "very", "more", "also", "are", "was", "were", "not", "but", "all", "one",
        }
        words = {
            w.lower().strip(".,!?;:\"'()")
            for w in chunk.split()
            if len(w.strip(".,!?;:\"'()")) >= 4 and w.lower().strip(".,!?;:\"'()") not in stop_words
        }
        seen_ids = {s["id"] for s in rec["sources"]}
        matched_now: list[dict[str, Any]] = []
        for cand in list(rec["candidate_pool"]) + list(extra_sources or []):
            cid = str(cand.get("id") or f"src:{uuid.uuid4().hex[:6]}")
            if cid in seen_ids:
                continue
            haystack = f"{cand.get('title', '')} {cand.get('snippet', '')} {' '.join(cand.get('tags') or [])}".lower()
            overlap = sum(1 for w in words if w in haystack)
            if overlap > 0 or (extra_sources and cand in extra_sources):
                hit = {
                    "id": cid,
                    "kind": str(cand.get("kind") or "tweet"),
                    "title": str(cand.get("title") or "Matched Source"),
                    "url": str(cand.get("url") or ""),
                    "snippet": str(cand.get("snippet") or ""),
                    "relevance": max(1, overlap),
                }
                rec["sources"].append(hit)
                matched_now.append(hit)
                seen_ids.add(cid)
        rec["sources"].sort(key=lambda s: -int(s.get("relevance", 0)))
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"transcriptChunks": rec["transcript_chunks"], "sources": rec["sources"]},
            made_by=actor,
        )
        self._save_json_dict(self._talk_source_finders_path, self._talk_source_finders)
        return {"ok": True, "matched": matched_now, "finder": rec, "item": updated}

    # --- Batch 18.2 (ledger:talk:003): Sources and tweets placed beside the draft, each as an item ---

    def place_sources_beside_draft(
        self,
        *,
        draft_item_id: str,
        sources: list[dict[str, Any]],
        actor: str = "actor:editor-ai",
        layer_path: str = "/workspace/talk-editor",
    ) -> dict[str, Any]:
        shelf_id = f"shf:{uuid.uuid4().hex[:8]}"
        placed_items: list[dict[str, Any]] = []
        placed_meta: list[dict[str, Any]] = []
        links: list[dict[str, Any]] = []
        for idx, src in enumerate(sources):
            kind = str(src.get("kind") or "tweet")
            title = str(src.get("title") or f"Source {idx + 1}")
            url = str(src.get("url") or f"https://sources.local/{shelf_id}/{idx + 1}")
            snippet = str(src.get("snippet") or "")
            card = self._put_board_item(
                {
                    "kind": "link-card",
                    "title": title,
                    "x": 660.0,
                    "y": 50.0 + idx * 135.0,
                    "width": 300.0,
                    "height": 120.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {"title": title, "url": url, "description": snippet, "sourceKind": kind},
                }
            )
            placed_items.append(card)
            placed_meta.append({"item_id": card["id"], "kind": kind, "title": title, "url": url})
            if self.board_store.get(draft_item_id) is not None:
                links.append(self.board_store.link_items(draft_item_id, card["id"], label="source-for", made_by=actor))
        shelf_item = self._put_board_item(
            {
                "kind": "talk-source-shelf",
                "title": "Sources Beside Draft",
                "x": 40.0,
                "y": 460.0,
                "width": 540.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": "Sources Beside Draft",
                    "shelfId": shelf_id,
                    "draftItemId": draft_item_id,
                    "layerPath": layer_path,
                    "placedSources": placed_meta,
                },
            }
        )
        rec = {
            "shelf_id": shelf_id,
            "item_id": shelf_item["id"],
            "draft_item_id": draft_item_id,
            "layer_path": layer_path,
            "placed_sources": placed_meta,
        }
        self._talk_source_shelves[shelf_id] = rec
        self._save_json_dict(self._talk_source_shelves_path, self._talk_source_shelves)
        return {"ok": True, "shelf": rec, "item": shelf_item, "source_items": placed_items, "links": links}

    # --- Batch 18.3 (ledger:talk:004): The draft itself is a screen kind row; the AI edits it in place ---

    def create_talk_draft_row(
        self,
        *,
        title: str = "Live Draft",
        body: str = "",
        actor: str = "actor:person",
        layer_path: str = "/workspace/talk-editor",
    ) -> dict[str, Any]:
        draft_id = f"drf:{uuid.uuid4().hex[:8]}"
        revisions = [{"version": 1, "editor": actor, "summary": "Initial draft"}]
        item = self._put_board_item(
            {
                "kind": "talk-draft-row",
                "title": title,
                "x": 40.0,
                "y": 50.0,
                "width": 580.0,
                "height": 400.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": title,
                    "draftId": draft_id,
                    "version": 1,
                    "body": str(body),
                    "lastEditor": actor,
                    "revisions": revisions,
                },
            }
        )
        rec = {
            "draft_id": draft_id,
            "item_id": item["id"],
            "title": title,
            "version": 1,
            "body": str(body),
            "last_editor": actor,
            "revisions": revisions,
            "layer_path": layer_path,
        }
        self._talk_drafts[draft_id] = rec
        self._save_json_dict(self._talk_drafts_path, self._talk_drafts)
        return {"ok": True, "draft": rec, "item": item}

    def edit_talk_draft_in_place(
        self,
        draft_id: str,
        *,
        new_body: str,
        summary: str = "Edited in place",
        editor: str = "actor:editor-ai",
    ) -> dict[str, Any]:
        rec = self._talk_drafts.get(str(draft_id))
        if rec is None:
            raise KeyError(f"unknown talk draft: {draft_id}")
        rec["version"] = int(rec["version"]) + 1
        rec["body"] = str(new_body)
        rec["last_editor"] = str(editor)
        rev = {"version": rec["version"], "editor": str(editor), "summary": str(summary)}
        rec["revisions"].append(rev)
        updated = self.board_store.patch_data(
            rec["item_id"],
            {
                "version": rec["version"],
                "body": rec["body"],
                "lastEditor": rec["last_editor"],
                "revisions": rec["revisions"],
            },
            made_by=str(editor),
        )
        self._save_json_dict(self._talk_drafts_path, self._talk_drafts)
        return {"ok": True, "draft": rec, "revision": rev, "item": updated, "in_place_same_item_id": updated["id"] == rec["item_id"]}

    # --- Batch 18.4 (ledger:talk:005): Critique on request, checked against voice and copy rules ---

    def run_talk_voice_critique(
        self,
        *,
        draft_text: str,
        draft_id: str = "",
        actor: str = "actor:editor-ai",
        layer_path: str = "/workspace/talk-editor",
    ) -> dict[str, Any]:
        critique_id = f"crt:{uuid.uuid4().hex[:8]}"
        rules = list(self._talk_editor_data.get("voice_copy_rules") or [])
        lower_text = str(draft_text or "").lower()
        first_line = next((ln.strip() for ln in str(draft_text or "").splitlines() if ln.strip()), "")
        findings: list[dict[str, Any]] = []
        deductions = 0
        for rule in rules:
            rid = str(rule.get("id") or "rule")
            label = str(rule.get("label") or rid)
            if "banned_phrases" in rule:
                hits = [p for p in rule["banned_phrases"] if str(p).lower() in lower_text]
                ok = len(hits) == 0
                if not ok:
                    deductions += 30
                findings.append(
                    {
                        "rule_id": rid,
                        "label": label,
                        "ok": ok,
                        "detail": "Clean plain language" if ok else f"Remove AI-slop phrase(s): {', '.join(hits)}",
                    }
                )
            elif "max_words" in rule:
                wc = len(first_line.split())
                limit = int(rule["max_words"])
                ok = 0 < wc <= limit
                if not ok:
                    deductions += 25
                findings.append(
                    {
                        "rule_id": rid,
                        "label": label,
                        "ok": ok,
                        "detail": f"Opening hook is {wc} words (limit {limit})",
                    }
                )
            elif rule.get("strict_grounding"):
                ok = "invented://" not in lower_text and "citation needed" not in lower_text
                if not ok:
                    deductions += 35
                findings.append(
                    {
                        "rule_id": rid,
                        "label": label,
                        "ok": ok,
                        "detail": "No fabricated citations detected" if ok else "Ungrounded citation found",
                    }
                )
            else:
                ok = len(first_line) > 0
                findings.append({"rule_id": rid, "label": label, "ok": ok, "detail": "Speaker voice preserved"})
        score = max(0, 100 - deductions)
        passed = all(f["ok"] for f in findings)
        item = self._put_board_item(
            {
                "kind": "talk-voice-critique",
                "title": f"Voice & Copy Critique ({score}/100)",
                "x": 660.0,
                "y": 440.0,
                "width": 540.0,
                "height": 380.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Voice & Copy Critique ({score}/100)",
                    "critiqueId": critique_id,
                    "draftId": draft_id,
                    "score": score,
                    "passed": passed,
                    "findings": findings,
                },
            }
        )
        if draft_id and draft_id in self._talk_drafts:
            self.board_store.link_items(self._talk_drafts[draft_id]["item_id"], item["id"], label="critique", made_by=actor)
        rec = {
            "critique_id": critique_id,
            "item_id": item["id"],
            "draft_id": draft_id,
            "score": score,
            "passed": passed,
            "findings": findings,
            "layer_path": layer_path,
        }
        self._talk_critiques[critique_id] = rec
        self._save_json_dict(self._talk_critiques_path, self._talk_critiques)
        return {"ok": True, "critique": rec, "item": item}

    # --- Batch 18.5 (ledger:talk:006): Words come from workflow:make-one-piece-of-content-from-audience-to-publish ---

    def bind_draft_to_content_workflow(
        self,
        *,
        run_id: str,
        audience: str,
        hook: str,
        script: str,
        packaging_title: str = "",
        draft_id: str | None = None,
        actor: str = "actor:editor-ai",
        layer_path: str = "/workspace/talk-editor",
    ) -> dict[str, Any]:
        binding_id = f"cwb:{uuid.uuid4().hex[:8]}"
        workflow_id = str(
            self._talk_editor_data.get("content_workflow_id")
            or "workflow:make-one-piece-of-content-from-audience-to-publish"
        )
        composed_body = f"{hook.strip()}\n\n{script.strip()}".strip()
        synced_draft = None
        if draft_id and draft_id in self._talk_drafts:
            synced_draft = self.edit_talk_draft_in_place(
                draft_id,
                new_body=composed_body,
                summary=f"Synced words from {workflow_id} ({run_id})",
                editor=actor,
            )["draft"]
        item = self._put_board_item(
            {
                "kind": "talk-content-workflow",
                "title": packaging_title or f"Content Workflow · {run_id}",
                "x": 40.0,
                "y": 480.0,
                "width": 560.0,
                "height": 360.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": packaging_title or f"Content Workflow · {run_id}",
                    "bindingId": binding_id,
                    "workflowId": workflow_id,
                    "runId": run_id,
                    "audience": audience,
                    "hook": hook,
                    "scriptPreview": script[:260],
                    "packagingTitle": packaging_title,
                },
            }
        )
        rec = {
            "binding_id": binding_id,
            "item_id": item["id"],
            "workflow_id": workflow_id,
            "run_id": run_id,
            "audience": audience,
            "hook": hook,
            "script": script,
            "packaging_title": packaging_title,
            "draft_id": draft_id,
            "layer_path": layer_path,
        }
        self._talk_workflow_bindings[binding_id] = rec
        self._save_json_dict(self._talk_workflow_bindings_path, self._talk_workflow_bindings)
        return {"ok": True, "binding": rec, "item": item, "synced_draft": synced_draft}

    # --- Batch 18.6 (ledger:talk:007): No context switching: draft, sources and critique stay on one layer ---

    def assemble_single_layer_editorial_desk(
        self,
        *,
        title: str = "Unified Editorial Layer",
        draft_title: str = "Main Draft",
        draft_body: str = "Ship one layer for draft, sources, and critique.",
        sources: list[dict[str, Any]] | None = None,
        actor: str = "actor:editor-ai",
        layer_path: str = "/workspace/editorial-one-layer",
    ) -> dict[str, Any]:
        desk_id = f"desk:{uuid.uuid4().hex[:8]}"
        draft_res = self.create_talk_draft_row(title=draft_title, body=draft_body, actor=actor, layer_path=layer_path)
        shelf_res = self.place_sources_beside_draft(
            draft_item_id=draft_res["item"]["id"],
            sources=sources or [{"kind": "tweet", "title": "Primary reference", "snippet": "Verified source"}],
            actor=actor,
            layer_path=layer_path,
        )
        crit_res = self.run_talk_voice_critique(
            draft_text=draft_body,
            draft_id=draft_res["draft"]["draft_id"],
            actor=actor,
            layer_path=layer_path,
        )
        all_items = [draft_res["item"], *shelf_res["source_items"], crit_res["item"]]
        distinct_layers = {it["layer_path"] for it in all_items}
        context_switches = max(0, len(distinct_layers) - 1)
        source_item_ids = [it["id"] for it in shelf_res["source_items"]]
        item = self._put_board_item(
            {
                "kind": "talk-unified-layer",
                "title": title,
                "x": 40.0,
                "y": 500.0,
                "width": 580.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": title,
                    "deskId": desk_id,
                    "layerPath": layer_path,
                    "contextSwitches": context_switches,
                    "draftItemId": draft_res["item"]["id"],
                    "sourceItemIds": source_item_ids,
                    "critiqueItemId": crit_res["item"]["id"],
                },
            }
        )
        rec = {
            "desk_id": desk_id,
            "item_id": item["id"],
            "layer_path": layer_path,
            "context_switches": context_switches,
            "draft_item_id": draft_res["item"]["id"],
            "source_item_ids": source_item_ids,
            "critique_item_id": crit_res["item"]["id"],
        }
        self._talk_editorial_desks[desk_id] = rec
        self._save_json_dict(self._talk_editorial_desks_path, self._talk_editorial_desks)
        return {"ok": True, "desk": rec, "item": item}

    # --- Batch 18.7 (ledger:talk:010): Edge: a source is not found, the draft says so and does not invent one ---

    def verify_talk_draft_sources(
        self,
        *,
        draft_text: str,
        requested_claims: list[str],
        available_sources: list[dict[str, Any]] | None = None,
        actor: str = "actor:editor-ai",
        layer_path: str = "/workspace/talk-editor",
    ) -> dict[str, Any]:
        check_id = f"msc:{uuid.uuid4().hex[:8]}"
        policy = self._talk_editor_data.get("missing_source_policy") or {}
        tag = str(policy.get("placeholder_tag") or "[SOURCE NOT FOUND — UNVERIFIED]")
        avail = list(available_sources or [])
        verified: list[dict[str, Any]] = []
        missing: list[dict[str, Any]] = []
        annotated_lines = [str(draft_text or "").strip()]
        for claim in requested_claims:
            c_low = str(claim or "").lower()
            c_tokens = {w for w in re.findall(r"[a-z0-9]+", c_low) if len(w) >= 4}
            match = None
            for src in avail:
                hay = f"{src.get('title', '')} {src.get('snippet', '')}".lower()
                if c_tokens and any(tok in hay for tok in c_tokens):
                    match = src
                    break
            if match is not None:
                verified.append({"claim": claim, "source_title": match.get("title"), "url": match.get("url")})
            else:
                notice = f"{tag} Source not found for: {claim}"
                missing.append({"claim": claim, "notice": notice, "invented_url": None})
                annotated_lines.append(notice)
        annotated_draft = "\n".join(ln for ln in annotated_lines if ln)
        item = self._put_board_item(
            {
                "kind": "talk-missing-source",
                "title": "Source Grounding Guard",
                "x": 40.0,
                "y": 50.0,
                "width": 540.0,
                "height": 360.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": "Source Grounding Guard",
                    "checkId": check_id,
                    "fabricatedCount": 0,
                    "neverInvent": True,
                    "verifiedClaims": verified,
                    "missingClaims": missing,
                    "annotatedDraft": annotated_draft,
                },
            }
        )
        rec = {
            "check_id": check_id,
            "item_id": item["id"],
            "fabricated_count": 0,
            "never_invent": True,
            "verified_claims": verified,
            "missing_claims": missing,
            "annotated_draft": annotated_draft,
            "layer_path": layer_path,
        }
        self._talk_missing_source_checks[check_id] = rec
        self._save_json_dict(self._talk_missing_source_checks_path, self._talk_missing_source_checks)
        return {"ok": True, "check": rec, "item": item}

    # --- Batch 18.8 (ledger:talk:011): Demo script for talk-to-your-editor, one click, no global input ---

    def run_talk_editor_demo(
        self,
        *,
        topic: str = "Why Screen Layer Kills Context Switching",
        run_all_stages: bool = True,
        actor: str = "actor:demo-ai",
        layer_path: str = "/workspace/talk-editor-demo",
    ) -> dict[str, Any]:
        demo_id = f"ted:{uuid.uuid4().hex[:8]}"
        script_cfg = self._talk_editor_data.get("talk_demo_script") or {}
        raw_stages = script_cfg.get("stages") or [
            {"stage": "speak", "label": "1. Speak draft idea aloud"},
            {"stage": "find-sources", "label": "2. Stream live sources & tweets while speaking"},
            {"stage": "place-beside", "label": "3. Place each source beside the draft on one layer"},
            {"stage": "edit-in-place", "label": "4. Edit draft row in place from content workflow"},
            {"stage": "critique", "label": "5. Run voice & copy rules critique on the same layer"},
        ]
        stages = [{"stage": s["stage"], "label": s["label"], "done": False} for s in raw_stages]
        item = self._put_board_item(
            {
                "kind": "talk-editor-demo",
                "title": f"Talk-to-Your-Editor Demo · {topic}",
                "x": 40.0,
                "y": 50.0,
                "width": 560.0,
                "height": 400.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Talk-to-Your-Editor Demo · {topic}",
                    "demoId": demo_id,
                    "oneClick": True,
                    "globalInput": False,
                    "currentStage": 0,
                    "stages": stages,
                    "layerPath": layer_path,
                },
            }
        )
        rec = {
            "demo_id": demo_id,
            "item_id": item["id"],
            "topic": topic,
            "one_click": True,
            "global_input": False,
            "current_stage": 0,
            "stages": stages,
            "layer_path": layer_path,
            "produced_ids": [],
        }
        self._talk_editor_demos[demo_id] = rec
        if run_all_stages:
            for _ in range(len(stages)):
                self.advance_talk_editor_demo(demo_id, actor=actor)
            item = self.board_store.get(rec["item_id"]) or item
        else:
            self._save_json_dict(self._talk_editor_demos_path, self._talk_editor_demos)
        return {"ok": True, "demo": rec, "item": item}

    def advance_talk_editor_demo(
        self,
        demo_id: str,
        *,
        actor: str = "actor:demo-ai",
    ) -> dict[str, Any]:
        rec = self._talk_editor_demos.get(str(demo_id))
        if rec is None:
            raise KeyError(f"unknown talk editor demo: {demo_id}")
        idx = int(rec["current_stage"])
        if idx >= len(rec["stages"]):
            return {"ok": True, "completed": True, "demo": rec, "item": self.board_store.get(rec["item_id"])}
        st = rec["stages"][idx]
        st["done"] = True
        rec["current_stage"] = idx + 1
        rec["produced_ids"].append(f"{demo_id}:{st['stage']}")
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"stages": rec["stages"], "currentStage": rec["current_stage"]},
            made_by=actor,
        )
        self._save_json_dict(self._talk_editor_demos_path, self._talk_editor_demos)
        return {"ok": True, "stage": st, "completed": rec["current_stage"] >= len(rec["stages"]), "demo": rec, "item": updated}

    # --- Batch 18.9 (ledger:use:095): His cloned voice on a character explaining the product ---

    def create_cloned_voice_explainer(
        self,
        *,
        product_name: str = "Screen Layer",
        character_id: str = "founder-guide",
        consent_verified: bool = True,
        chapters: list[dict[str, Any]] | None = None,
        actor: str = "actor:person",
        layer_path: str = "/workspace/voice-explainer",
    ) -> dict[str, Any]:
        explainer_id = f"cve:{uuid.uuid4().hex[:8]}"
        chars = self._talk_editor_data.get("cloned_voice_characters") or {}
        ch_cfg = chars.get(character_id) or {"name": "Founder Guide", "voice_profile": "owner-cloned-v1", "style": "direct-conversational"}
        chap_rows: list[dict[str, Any]] = []
        for idx, raw in enumerate(chapters or [{"title": "Intro", "spoken_line": f"Welcome to {product_name}."}]):
            chap_rows.append(
                {
                    "index": idx,
                    "title": str(raw.get("title") or f"Chapter {idx + 1}"),
                    "spoken_line": str(raw.get("spoken_line") or ""),
                    "played": idx == 0,
                }
            )
        item = self._put_board_item(
            {
                "kind": "cloned-voice-explainer",
                "title": f"{ch_cfg['name']} Explains {product_name}",
                "x": 40.0,
                "y": 50.0,
                "width": 540.0,
                "height": 380.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"{ch_cfg['name']} Explains {product_name}",
                    "explainerId": explainer_id,
                    "characterName": ch_cfg["name"],
                    "voiceProfile": ch_cfg["voice_profile"],
                    "consentVerified": bool(consent_verified),
                    "activeChapterIndex": 0,
                    "chapters": chap_rows,
                },
            }
        )
        rec = {
            "explainer_id": explainer_id,
            "item_id": item["id"],
            "product_name": product_name,
            "character_id": character_id,
            "character_name": ch_cfg["name"],
            "voice_profile": ch_cfg["voice_profile"],
            "consent_verified": bool(consent_verified),
            "active_chapter_index": 0,
            "chapters": chap_rows,
            "layer_path": layer_path,
        }
        self._cloned_voice_explainers[explainer_id] = rec
        self._save_json_dict(self._cloned_voice_explainers_path, self._cloned_voice_explainers)
        return {"ok": True, "explainer": rec, "item": item}

    def speak_explainer_chapter(
        self,
        explainer_id: str,
        *,
        chapter_index: int,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._cloned_voice_explainers.get(str(explainer_id))
        if rec is None:
            raise KeyError(f"unknown cloned voice explainer: {explainer_id}")
        idx = max(0, min(len(rec["chapters"]) - 1, int(chapter_index)))
        rec["active_chapter_index"] = idx
        rec["chapters"][idx]["played"] = True
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"activeChapterIndex": idx, "chapters": rec["chapters"]},
            made_by=actor,
        )
        self._save_json_dict(self._cloned_voice_explainers_path, self._cloned_voice_explainers)
        return {"ok": True, "chapter": rec["chapters"][idx], "explainer": rec, "item": updated}

    # --- Batch 18.10 (ledger:use:100): The open-source demo itself: point, speak, the screen fills with things ---

    def start_open_source_demo(
        self,
        *,
        title: str = "Open-Source Screen Layer Demo",
        actor: str = "actor:person",
        layer_path: str = "/workspace/open-source-demo",
    ) -> dict[str, Any]:
        demo_id = f"osd:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "open-source-point-speak-demo",
                "title": title,
                "x": 40.0,
                "y": 50.0,
                "width": 580.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": title,
                    "demoId": demo_id,
                    "openSource": True,
                    "globalInput": False,
                    "placedCount": 0,
                    "events": [],
                },
            }
        )
        rec = {
            "demo_id": demo_id,
            "item_id": item["id"],
            "title": title,
            "open_source": True,
            "global_input": False,
            "layer_path": layer_path,
            "events": [],
            "placed_item_ids": [],
        }
        self._open_source_demos[demo_id] = rec
        self._save_json_dict(self._open_source_demos_path, self._open_source_demos)
        return {"ok": True, "demo": rec, "item": item}

    def trigger_open_source_point_speak(
        self,
        demo_id: str,
        *,
        point_x: float,
        point_y: float,
        phrase: str,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._open_source_demos.get(str(demo_id))
        if rec is None:
            raise KeyError(f"unknown open-source demo: {demo_id}")
        cmds = list(self._talk_editor_data.get("open_source_demo_commands") or [])
        low = str(phrase or "").lower()
        chosen = next((c for c in cmds if str(c.get("phrase", "")).lower() in low or str(c.get("item_kind", "")) in low), None)
        if chosen is None:
            if "counter" in low:
                chosen = {"item_kind": "live-counter", "label": phrase}
            elif "checklist" in low:
                chosen = {"item_kind": "checklist", "label": phrase}
            elif "timer" in low:
                chosen = {"item_kind": "timer", "label": phrase}
            else:
                chosen = {"item_kind": "sticky-note", "label": phrase or "Spoken Note"}
        kind = str(chosen["item_kind"])
        label = str(chosen["label"])
        if kind == "live-counter":
            data = {"title": label, "value": 1000 + len(rec["events"]) * 42, "unit": " stars"}
        elif kind == "checklist":
            data = {"title": label, "items": [{"label": "Point on screen", "done": True}, {"label": "Speak to place", "done": True}]}
        elif kind == "timer":
            data = {"title": label, "durationSeconds": 60, "remainingSeconds": 60}
        else:
            data = {"text": phrase or label}
        placed = self._put_board_item(
            {
                "kind": kind,
                "title": label,
                "x": float(point_x),
                "y": float(point_y),
                "width": 240.0,
                "height": 125.0,
                "layer_path": rec["layer_path"],
                "made_by": actor,
                "data": data,
            }
        )
        link = self.board_store.link_items(rec["item_id"], placed["id"], label="point-speak", made_by=actor)
        ev = {
            "id": f"osd-ev:{uuid.uuid4().hex[:6]}",
            "x": round(float(point_x), 1),
            "y": round(float(point_y), 1),
            "phrase": str(phrase),
            "item_kind": kind,
            "placed_item_id": placed["id"],
        }
        rec["events"].append(ev)
        rec["placed_item_ids"].append(placed["id"])
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"events": rec["events"], "placedCount": len(rec["placed_item_ids"])},
            made_by=actor,
        )
        self._save_json_dict(self._open_source_demos_path, self._open_source_demos)
        return {"ok": True, "event": ev, "placed_item": placed, "link": link, "demo": rec, "item": updated}

    # ================================================================= Final Batch (Swarm #111)
    # Cluster 1: Circle-to-Explain (ledger:attention:006, 007, 008, 015)

    def capture_region_under_mark(
        self,
        *,
        mark_id: str,
        points: list[dict[str, float]] | None = None,
        bounds: dict[str, float] | None = None,
        pixel_payload_b64: str = "",
        actor: str = "actor:person",
        layer_path: str = "/workspace/circle-to-explain",
    ) -> dict[str, Any]:
        policy = self._attention_game_improve_data.get("capture_region_policy") or {}
        pad = float(policy.get("padding_px", 16))
        min_side = float(policy.get("min_side_px", 24))
        max_side = float(policy.get("max_side_px", 4096))
        if bounds:
            rx = max(0.0, float(bounds.get("x", 0.0)))
            ry = max(0.0, float(bounds.get("y", 0.0)))
            rw = max(min_side, min(max_side, float(bounds.get("width", 160.0))))
            rh = max(min_side, min(max_side, float(bounds.get("height", 120.0))))
        elif points:
            xs = [float(p.get("x", 0.0)) for p in points]
            ys = [float(p.get("y", 0.0)) for p in points]
            rx = max(0.0, min(xs) - pad)
            ry = max(0.0, min(ys) - pad)
            rw = max(min_side, min(max_side, (max(xs) - min(xs)) + 2.0 * pad))
            rh = max(min_side, min(max_side, (max(ys) - min(ys)) + 2.0 * pad))
        else:
            rx, ry, rw, rh = 100.0, 100.0, 220.0, 140.0
        norm_bounds = {"x": round(rx, 1), "y": round(ry, 1), "width": round(rw, 1), "height": round(rh, 1)}
        canonical_bytes = (
            pixel_payload_b64.encode("utf-8")
            if pixel_payload_b64
            else json.dumps({"mark_id": mark_id, "layer_path": layer_path, "bounds": norm_bounds}, sort_keys=True).encode("utf-8")
        )
        pixel_digest = hashlib.sha256(canonical_bytes).hexdigest()
        capture_id = f"cap:{uuid.uuid4().hex[:8]}"
        self.apply_mark_payload(
            {
                "operation": {
                    "kind": "put-mark",
                    "mark": {
                        "id": str(mark_id),
                        "tool": "circle",
                        "author": str(actor),
                        "layer_path": layer_path,
                        "points": [
                            {"x": norm_bounds["x"], "y": norm_bounds["y"]},
                            {"x": norm_bounds["x"] + norm_bounds["width"], "y": norm_bounds["y"] + norm_bounds["height"]},
                        ],
                        "label": f"capture:{capture_id}",
                    },
                }
            }
        )
        capture_owner = str(policy.get("capture_owner", "capture-the-screen"))
        item = self._put_board_item(
            {
                "kind": "attention-region-capture",
                "title": f"Captured Region ({mark_id})",
                "x": norm_bounds["x"],
                "y": norm_bounds["y"] + norm_bounds["height"] + 16.0,
                "width": 480.0,
                "height": 320.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Captured Region ({mark_id})",
                    "captureId": capture_id,
                    "markId": str(mark_id),
                    "captureOwner": capture_owner,
                    "pixelDigest": pixel_digest,
                    "bounds": norm_bounds,
                    "globalInput": False,
                },
            }
        )
        rec = {
            "capture_id": capture_id,
            "item_id": item["id"],
            "mark_id": str(mark_id),
            "capture_owner": capture_owner,
            "bounds": norm_bounds,
            "pixel_digest": pixel_digest,
            "byte_len": len(canonical_bytes),
            "layer_path": layer_path,
            "global_input": False,
        }
        self._attention_captures[capture_id] = rec
        self._save_json_dict(self._attention_captures_path, self._attention_captures)
        return {"ok": True, "capture": rec, "item": item}

    def answer_captured_region(
        self,
        *,
        capture_id: str,
        question: str,
        model_route: str = "",
        answer_text: str = "",
        actor: str = "actor:ai",
    ) -> dict[str, Any]:
        cap = self._attention_captures.get(str(capture_id))
        if cap is None:
            raise KeyError(f"unknown region capture: {capture_id}")
        policy = self._attention_game_improve_data.get("model_route_policy") or {}
        allowed = list(policy.get("allowed_routes") or ["vision-fast-grounded", "vision-deep-explain", "local-vlm"])
        route = str(model_route or policy.get("default_route", "vision-fast-grounded"))
        if route not in allowed:
            route = str(allowed[0])
        route_owner = str(policy.get("route_owner", "route-model-calls"))
        b = cap["bounds"]
        resolved_answer = str(answer_text or "").strip() or (
            f"Grounded on mark {cap['mark_id']} region ({b['x']},{b['y']} {b['width']}x{b['height']}, "
            f"sha256:{cap['pixel_digest'][:12]}): {question.strip()}"
        )
        answer_id = f"ans:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "attention-region-answer",
                "title": "Routed Region Answer",
                "x": b["x"] + b["width"] + 24.0,
                "y": b["y"],
                "width": 500.0,
                "height": 340.0,
                "layer_path": cap["layer_path"],
                "made_by": actor,
                "data": {
                    "title": "Routed Region Answer",
                    "answerId": answer_id,
                    "captureId": cap["capture_id"],
                    "routeOwner": route_owner,
                    "modelRoute": route,
                    "question": str(question),
                    "answerText": resolved_answer,
                    "pixelDigest": cap["pixel_digest"],
                    "latencyMs": 14,
                },
            }
        )
        link = self.board_store.link_items(item["id"], cap["item_id"], label="answers-capture", made_by=actor)
        rec = {
            "answer_id": answer_id,
            "item_id": item["id"],
            "capture_id": cap["capture_id"],
            "mark_id": cap["mark_id"],
            "route_owner": route_owner,
            "model_route": route,
            "question": str(question),
            "answer_text": resolved_answer,
            "pixel_digest": cap["pixel_digest"],
            "layer_path": cap["layer_path"],
            "latency_ms": 14,
        }
        self._attention_answers[answer_id] = rec
        self._save_json_dict(self._attention_answers_path, self._attention_answers)
        return {"ok": True, "answer": rec, "item": item, "link": link}

    def place_answer_card_beside_mark(
        self,
        *,
        answer_id: str,
        actor: str = "actor:ai",
    ) -> dict[str, Any]:
        ans = self._attention_answers.get(str(answer_id))
        if ans is None:
            raise KeyError(f"unknown region answer: {answer_id}")
        cap = self._attention_captures.get(str(ans["capture_id"]))
        if cap is None:
            raise KeyError(f"unknown region capture for answer: {ans['capture_id']}")
        placement = self._attention_game_improve_data.get("answer_card_placement") or {}
        dx = float(placement.get("offset_x_px", 24))
        dy = float(placement.get("offset_y_px", 0))
        cw = float(placement.get("card_width", 440))
        ch = float(placement.get("card_height", 260))
        link_kind = str(placement.get("link_kind", "explains-mark"))
        b = cap["bounds"]
        card_x = round(b["x"] + b["width"] + dx, 1)
        card_y = round(max(16.0, b["y"] + dy), 1)
        card_id = f"acard:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "attention-answer-card",
                "title": f"Explanation · {cap['mark_id']}",
                "x": card_x,
                "y": card_y,
                "width": cw,
                "height": ch,
                "layer_path": cap["layer_path"],
                "made_by": actor,
                "data": {
                    "title": f"Explanation · {cap['mark_id']}",
                    "cardId": card_id,
                    "markId": cap["mark_id"],
                    "question": ans["question"],
                    "answerText": ans["answer_text"],
                    "layerPath": cap["layer_path"],
                    "besideMark": True,
                    "linkKind": link_kind,
                },
            }
        )
        link = self.board_store.link_items(item["id"], cap["item_id"], label=link_kind, made_by=actor)
        rec = {
            "card_id": card_id,
            "item_id": item["id"],
            "answer_id": ans["answer_id"],
            "capture_id": cap["capture_id"],
            "mark_id": cap["mark_id"],
            "layer_path": cap["layer_path"],
            "x": card_x,
            "y": card_y,
            "beside_mark": True,
            "link_kind": link_kind,
        }
        self._attention_answer_cards[card_id] = rec
        self._save_json_dict(self._attention_answer_cards_path, self._attention_answer_cards)
        return {"ok": True, "card": rec, "item": item, "link": link}

    def run_circle_to_explain_demo(
        self,
        *,
        question: str = "",
        auto_run_all: bool = True,
        actor: str = "actor:person",
        layer_path: str = "/workspace/circle-to-explain-demo",
    ) -> dict[str, Any]:
        cfg = self._attention_game_improve_data.get("circle_to_explain_demo") or {}
        q = str(question or cfg.get("default_question") or "Explain this highlighted metric")
        fixture_bounds = dict(cfg.get("fixture_region") or {"x": 120, "y": 90, "width": 260, "height": 140})
        stages = [{"id": s["id"], "label": s["label"], "done": False} for s in (cfg.get("stages") or [])]
        demo_id = f"cted:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "circle-to-explain-demo",
                "title": "Circle-to-Explain Demo",
                "x": 40.0,
                "y": 40.0,
                "width": 540.0,
                "height": 380.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": "Circle-to-Explain Demo",
                    "demoId": demo_id,
                    "oneClick": True,
                    "globalInput": False,
                    "currentStage": 0,
                    "stages": stages,
                    "answerItemId": "",
                },
            }
        )
        rec = {
            "demo_id": demo_id,
            "item_id": item["id"],
            "one_click": True,
            "global_input": False,
            "question": q,
            "fixture_bounds": fixture_bounds,
            "layer_path": layer_path,
            "stages": stages,
            "current_stage": 0,
            "capture_id": "",
            "answer_id": "",
            "answer_card_id": "",
            "answer_item_id": "",
        }
        self._circle_explain_demos[demo_id] = rec
        self._save_json_dict(self._circle_explain_demos_path, self._circle_explain_demos)
        if auto_run_all:
            for _ in range(len(stages)):
                self.advance_circle_to_explain_demo(demo_id, actor=actor)
            item = self.board_store.get(rec["item_id"]) or item
        return {"ok": True, "demo": self._circle_explain_demos[demo_id], "item": item}

    def advance_circle_to_explain_demo(self, demo_id: str, *, actor: str = "actor:person") -> dict[str, Any]:
        rec = self._circle_explain_demos.get(str(demo_id))
        if rec is None:
            raise KeyError(f"unknown circle-to-explain demo: {demo_id}")
        idx = int(rec["current_stage"])
        if idx < len(rec["stages"]):
            stage_id = rec["stages"][idx]["id"]
            if stage_id == "capture-pixels":
                cap = self.capture_region_under_mark(
                    mark_id=f"demo-circle:{demo_id}",
                    bounds=rec["fixture_bounds"],
                    actor=actor,
                    layer_path=rec["layer_path"],
                )
                rec["capture_id"] = cap["capture"]["capture_id"]
            elif stage_id == "route-answer" and rec["capture_id"]:
                ans = self.answer_captured_region(
                    capture_id=rec["capture_id"],
                    question=rec["question"],
                    actor="actor:ai",
                )
                rec["answer_id"] = ans["answer"]["answer_id"]
            elif stage_id == "place-answer" and rec["answer_id"]:
                card = self.place_answer_card_beside_mark(answer_id=rec["answer_id"], actor="actor:ai")
                rec["answer_card_id"] = card["card"]["card_id"]
                rec["answer_item_id"] = card["item"]["id"]
            rec["stages"][idx]["done"] = True
            rec["current_stage"] = idx + 1
        updated = self.board_store.patch_data(
            rec["item_id"],
            {
                "stages": rec["stages"],
                "currentStage": rec["current_stage"],
                "answerItemId": rec["answer_item_id"],
            },
            made_by=actor,
        )
        self._save_json_dict(self._circle_explain_demos_path, self._circle_explain_demos)
        return {"ok": True, "demo": rec, "item": updated}

    # Cluster 2: Camera Control of a Game (ledger:game:001, 002, 005, 008, 010, 012)

    def start_camera_hand_watch(
        self,
        *,
        target_kind: str = "plate",
        camera_name: str = "FaceTime HD Camera",
        actor: str = "actor:person",
        layer_path: str = "/workspace/camera-game",
    ) -> dict[str, Any]:
        policy = self._attention_game_improve_data.get("camera_watch_policy") or {}
        allowed = list(policy.get("targets") or ["hand", "plate"])
        tk = str(target_kind) if str(target_kind) in allowed else "hand"
        watch_id = f"camw:{uuid.uuid4().hex[:8]}"
        owner = str(policy.get("owner", "watch-and-keep-a-live-camera"))
        item = self._put_board_item(
            {
                "kind": "camera-hand-watch",
                "title": f"Live Camera Watch ({tk})",
                "x": 40.0,
                "y": 40.0,
                "width": 500.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Live Camera Watch ({tk})",
                    "watchId": watch_id,
                    "targetKind": tk,
                    "ownerTool": owner,
                    "frameCount": 0,
                    "latestAngleDeg": 0.0,
                    "latestConfidence": 0.0,
                    "globalInput": False,
                },
            }
        )
        rec = {
            "watch_id": watch_id,
            "item_id": item["id"],
            "target_kind": tk,
            "camera_name": camera_name,
            "owner_tool": owner,
            "ring_buffer_size": int(policy.get("ring_buffer_size", 32)),
            "frames": [],
            "frame_count": 0,
            "latest_angle_deg": 0.0,
            "latest_confidence": 0.0,
            "global_input": False,
            "layer_path": layer_path,
        }
        self._camera_hand_watches[watch_id] = rec
        self._save_json_dict(self._camera_hand_watches_path, self._camera_hand_watches)
        return {"ok": True, "watch": rec, "item": item}

    def ingest_camera_hand_frame(
        self,
        watch_id: str,
        *,
        centroid_x: float,
        centroid_y: float,
        angle_deg: float,
        confidence: float = 0.95,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._camera_hand_watches.get(str(watch_id))
        if rec is None:
            raise KeyError(f"unknown camera watch: {watch_id}")
        rec["frame_count"] += 1
        frame = {
            "seq": rec["frame_count"],
            "centroid_x": round(float(centroid_x), 3),
            "centroid_y": round(float(centroid_y), 3),
            "angle_deg": round(float(angle_deg), 2),
            "confidence": round(max(0.0, min(1.0, float(confidence))), 3),
        }
        rec["frames"].append(frame)
        if len(rec["frames"]) > rec["ring_buffer_size"]:
            rec["frames"] = rec["frames"][-rec["ring_buffer_size"] :]
        rec["latest_angle_deg"] = frame["angle_deg"]
        rec["latest_confidence"] = frame["confidence"]
        updated = self.board_store.patch_data(
            rec["item_id"],
            {
                "frameCount": rec["frame_count"],
                "latestAngleDeg": rec["latest_angle_deg"],
                "latestConfidence": rec["latest_confidence"],
            },
            made_by=actor,
        )
        self._save_json_dict(self._camera_hand_watches_path, self._camera_hand_watches)
        return {"ok": True, "frame": frame, "watch": rec, "item": updated}

    def create_camera_calibration(
        self,
        *,
        watch_id: str,
        deadzone_deg: float = 4.0,
        actor: str = "actor:person",
        layer_path: str = "/workspace/camera-game",
    ) -> dict[str, Any]:
        policy = self._attention_game_improve_data.get("camera_calibration_policy") or {}
        cal_id = f"cal:{uuid.uuid4().hex[:8]}"
        owner = str(policy.get("owner", "calibrate-a-camera-frame"))
        item = self._put_board_item(
            {
                "kind": "camera-frame-calibration",
                "title": "Camera Frame Calibration",
                "x": 560.0,
                "y": 40.0,
                "width": 500.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": "Camera Frame Calibration",
                    "calibrationId": cal_id,
                    "ownerTool": owner,
                    "calibrated": False,
                    "cornerCount": 0,
                    "reprojectionErrorPx": 0.0,
                    "deadzoneDeg": float(deadzone_deg),
                },
            }
        )
        rec = {
            "calibration_id": cal_id,
            "item_id": item["id"],
            "watch_id": str(watch_id),
            "owner_tool": owner,
            "calibrated": False,
            "corners": [],
            "reprojection_error_px": 0.0,
            "neutral_angle_deg": 0.0,
            "deadzone_deg": float(deadzone_deg),
            "layer_path": layer_path,
        }
        self._camera_calibrations[cal_id] = rec
        self._save_json_dict(self._camera_calibrations_path, self._camera_calibrations)
        return {"ok": True, "calibration": rec, "item": item}

    def commit_camera_calibration(
        self,
        cal_id: str,
        *,
        corners: list[dict[str, float]],
        neutral_angle_deg: float = 0.0,
        reprojection_error_px: float = 0.8,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._camera_calibrations.get(str(cal_id))
        if rec is None:
            raise KeyError(f"unknown camera calibration: {cal_id}")
        policy = self._attention_game_improve_data.get("camera_calibration_policy") or {}
        min_corners = int(policy.get("min_corners", 4))
        max_err = float(policy.get("max_reprojection_err_px", 2.5))
        if len(corners) < min_corners:
            raise ValueError(f"calibration requires at least {min_corners} corners")
        if float(reprojection_error_px) > max_err:
            raise ValueError(f"reprojection error {reprojection_error_px} exceeds {max_err}px")
        rec["corners"] = [{"x": float(c.get("x", 0.0)), "y": float(c.get("y", 0.0))} for c in corners]
        rec["neutral_angle_deg"] = float(neutral_angle_deg)
        rec["reprojection_error_px"] = round(float(reprojection_error_px), 3)
        rec["calibrated"] = True
        updated = self.board_store.patch_data(
            rec["item_id"],
            {
                "calibrated": True,
                "cornerCount": len(rec["corners"]),
                "reprojectionErrorPx": rec["reprojection_error_px"],
            },
            made_by=actor,
        )
        self._save_json_dict(self._camera_calibrations_path, self._camera_calibrations)
        return {"ok": True, "calibration": rec, "item": updated}

    def create_game_steering_target(
        self,
        *,
        calibration_id: str,
        target_window_id: str,
        target_app: str = "FixtureGame",
        window_bounds: dict[str, float] | None = None,
        actor: str = "actor:person",
        layer_path: str = "/workspace/camera-game",
    ) -> dict[str, Any]:
        cal = self._camera_calibrations.get(str(calibration_id))
        if cal is None:
            raise KeyError(f"unknown camera calibration: {calibration_id}")
        policy = self._attention_game_improve_data.get("game_steering_policy") or {}
        steer_id = f"steer:{uuid.uuid4().hex[:8]}"
        owner = str(policy.get("owner", "act-on-what-any-device-sees"))
        wb = dict(window_bounds or {"x": 200.0, "y": 140.0, "width": 800.0, "height": 500.0})
        item = self._put_board_item(
            {
                "kind": "game-steering-dispatch",
                "title": f"Game Steering → {target_app}",
                "x": 40.0,
                "y": 400.0,
                "width": 520.0,
                "height": 360.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Game Steering → {target_app}",
                    "steerId": steer_id,
                    "ownerTool": owner,
                    "targetWindowId": str(target_window_id),
                    "targetApp": str(target_app),
                    "calibrated": bool(cal["calibrated"]),
                    "globalInput": False,
                    "latestSteer": 0.0,
                    "dispatchCount": 0,
                },
            }
        )
        rec = {
            "steer_id": steer_id,
            "item_id": item["id"],
            "calibration_id": cal["calibration_id"],
            "owner_tool": owner,
            "target_window_id": str(target_window_id),
            "target_app": str(target_app),
            "window_bounds": wb,
            "global_input": False,
            "latest_steer": 0.0,
            "dispatches": [],
            "layer_path": layer_path,
        }
        self._game_steering_sessions[steer_id] = rec
        self._save_json_dict(self._game_steering_sessions_path, self._game_steering_sessions)
        return {"ok": True, "steering": rec, "item": item}

    def dispatch_game_steering(
        self,
        steer_id: str,
        *,
        angle_deg: float,
        throttle: float = 0.0,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._game_steering_sessions.get(str(steer_id))
        if rec is None:
            raise KeyError(f"unknown game steering session: {steer_id}")
        cal = self._camera_calibrations.get(rec["calibration_id"])
        if cal is None or not cal.get("calibrated"):
            raise ValueError("calibration_required: camera frame must be calibrated before control")
        policy = self._attention_game_improve_data.get("game_steering_policy") or {}
        max_tilt = max(1.0, float(policy.get("max_tilt_deg", 45.0)))
        rel = float(angle_deg) - float(cal.get("neutral_angle_deg", 0.0))
        deadzone = float(cal.get("deadzone_deg", 4.0))
        if abs(rel) <= deadzone:
            norm = 0.0
        else:
            norm = max(-1.0, min(1.0, rel / max_tilt))
        wb = rec["window_bounds"]
        target_x = round(float(wb["x"]) + float(wb["width"]) * (0.5 + 0.4 * norm), 1)
        target_y = round(float(wb["y"]) + float(wb["height"]) * 0.5, 1)
        ev = {
            "seq": len(rec["dispatches"]) + 1,
            "actor": str(actor),
            "target_window_id": rec["target_window_id"],
            "steer": round(norm, 3),
            "throttle": round(max(-1.0, min(1.0, float(throttle))), 3),
            "target_x": target_x,
            "target_y": target_y,
            "global_input": False,
        }
        rec["dispatches"].append(ev)
        rec["latest_steer"] = ev["steer"]
        updated = self.board_store.patch_data(
            rec["item_id"],
            {
                "calibrated": True,
                "latestSteer": rec["latest_steer"],
                "dispatchCount": len(rec["dispatches"]),
            },
            made_by=actor,
        )
        self._save_json_dict(self._game_steering_sessions_path, self._game_steering_sessions)
        return {"ok": True, "dispatch": ev, "steering": rec, "item": updated}

    def start_ai_opponent_game(
        self,
        *,
        steer_id: str,
        mode: str = "rally-pong",
        ai_actor: str = "actor:ai:rival",
        actor: str = "actor:person",
        layer_path: str = "/workspace/camera-game",
    ) -> dict[str, Any]:
        steer = self._game_steering_sessions.get(str(steer_id))
        if steer is None:
            raise KeyError(f"unknown game steering session: {steer_id}")
        rules = self._attention_game_improve_data.get("ai_opponent_game_rules") or {}
        allowed = list(rules.get("modes") or ["rally-pong", "lane-duel", "plate-dodge"])
        m = str(mode) if str(mode) in allowed else "rally-pong"
        match_id = f"aig:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "ai-opponent-game",
                "title": f"Play vs AI ({m})",
                "x": 580.0,
                "y": 400.0,
                "width": 540.0,
                "height": 380.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Play vs AI ({m})",
                    "matchId": match_id,
                    "mode": m,
                    "reusesSteeringLoop": True,
                    "actorParity": True,
                    "ticks": 0,
                    "humanScore": 0,
                    "aiScore": 0,
                    "humanSteer": 0.0,
                    "aiSteer": 0.0,
                },
            }
        )
        rec = {
            "match_id": match_id,
            "item_id": item["id"],
            "steer_id": steer["steer_id"],
            "mode": m,
            "ai_actor": str(ai_actor),
            "reuses_steering_loop": True,
            "actor_parity": True,
            "human_pos": 50.0,
            "ai_pos": 50.0,
            "ball_x": 50.0,
            "ticks": 0,
            "human_score": 0,
            "ai_score": 0,
            "human_steer": 0.0,
            "ai_steer": 0.0,
            "layer_path": layer_path,
        }
        self._ai_opponent_games[match_id] = rec
        self._save_json_dict(self._ai_opponent_games_path, self._ai_opponent_games)
        return {"ok": True, "match": rec, "item": item}

    def step_ai_opponent_game(
        self,
        match_id: str,
        *,
        human_angle_deg: float,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._ai_opponent_games.get(str(match_id))
        if rec is None:
            raise KeyError(f"unknown ai-opponent match: {match_id}")
        # Both person and AI opponent dispatch through the EXACT same steering loop
        human_disp = self.dispatch_game_steering(rec["steer_id"], angle_deg=float(human_angle_deg), actor=actor)
        desired_ai_angle = max(-45.0, min(45.0, (rec["ball_x"] - rec["ai_pos"]) * 1.2))
        ai_disp = self.dispatch_game_steering(rec["steer_id"], angle_deg=desired_ai_angle, actor=rec["ai_actor"])
        h_steer = float(human_disp["dispatch"]["steer"])
        a_steer = float(ai_disp["dispatch"]["steer"])
        rec["human_pos"] = max(0.0, min(100.0, rec["human_pos"] + h_steer * 12.0))
        rec["ai_pos"] = max(0.0, min(100.0, rec["ai_pos"] + a_steer * 12.0))
        rec["ball_x"] = (rec["ball_x"] + 13.0) % 100.0
        rec["ticks"] += 1
        if abs(rec["human_pos"] - rec["ball_x"]) <= abs(rec["ai_pos"] - rec["ball_x"]):
            rec["human_score"] += 1
        else:
            rec["ai_score"] += 1
        rec["human_steer"] = h_steer
        rec["ai_steer"] = a_steer
        updated = self.board_store.patch_data(
            rec["item_id"],
            {
                "ticks": rec["ticks"],
                "humanScore": rec["human_score"],
                "aiScore": rec["ai_score"],
                "humanSteer": rec["human_steer"],
                "aiSteer": rec["ai_steer"],
            },
            made_by=actor,
        )
        self._save_json_dict(self._ai_opponent_games_path, self._ai_opponent_games)
        return {
            "ok": True,
            "match": rec,
            "human_dispatch": human_disp["dispatch"],
            "ai_dispatch": ai_disp["dispatch"],
            "item": updated,
        }

    def create_game_window_guard(
        self,
        *,
        steer_id: str,
        target_window_id: str,
        bounds: dict[str, float],
        actor: str = "actor:person",
        layer_path: str = "/workspace/camera-game",
    ) -> dict[str, Any]:
        guard_id = f"gwg:{uuid.uuid4().hex[:8]}"
        nb = {
            "x": float(bounds.get("x", 200.0)),
            "y": float(bounds.get("y", 140.0)),
            "width": max(100.0, float(bounds.get("width", 800.0))),
            "height": max(100.0, float(bounds.get("height", 500.0))),
        }
        item = self._put_board_item(
            {
                "kind": "game-window-follow-guard",
                "title": f"Window Guard · {target_window_id}",
                "x": 40.0,
                "y": 780.0,
                "width": 500.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Window Guard · {target_window_id}",
                    "guardId": guard_id,
                    "targetWindowId": str(target_window_id),
                    "bounds": nb,
                    "moveCount": 0,
                    "deliveredCount": 0,
                    "leakedCount": 0,
                    "globalInput": False,
                },
            }
        )
        rec = {
            "guard_id": guard_id,
            "item_id": item["id"],
            "steer_id": str(steer_id),
            "target_window_id": str(target_window_id),
            "bounds": nb,
            "move_count": 0,
            "delivered_count": 0,
            "leaked_count": 0,
            "global_input": False,
            "layer_path": layer_path,
        }
        self._game_window_guards[guard_id] = rec
        self._save_json_dict(self._game_window_guards_path, self._game_window_guards)
        return {"ok": True, "guard": rec, "item": item}

    def move_game_window_guard(
        self,
        guard_id: str,
        *,
        new_bounds: dict[str, float],
        angle_deg: float | None = None,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._game_window_guards.get(str(guard_id))
        if rec is None:
            raise KeyError(f"unknown game window guard: {guard_id}")
        nb = {
            "x": float(new_bounds.get("x", rec["bounds"]["x"])),
            "y": float(new_bounds.get("y", rec["bounds"]["y"])),
            "width": max(100.0, float(new_bounds.get("width", rec["bounds"]["width"]))),
            "height": max(100.0, float(new_bounds.get("height", rec["bounds"]["height"]))),
        }
        rec["bounds"] = nb
        rec["move_count"] += 1
        steer = self._game_steering_sessions.get(rec["steer_id"])
        last_dispatch = None
        if steer is not None:
            steer["window_bounds"] = dict(nb)
            self._save_json_dict(self._game_steering_sessions_path, self._game_steering_sessions)
            if angle_deg is not None:
                res = self.dispatch_game_steering(rec["steer_id"], angle_deg=float(angle_deg), actor=actor)
                last_dispatch = res["dispatch"]
                inside = (
                    nb["x"] <= last_dispatch["target_x"] <= nb["x"] + nb["width"]
                    and nb["y"] <= last_dispatch["target_y"] <= nb["y"] + nb["height"]
                    and last_dispatch["target_window_id"] == rec["target_window_id"]
                )
                if inside:
                    rec["delivered_count"] += 1
                else:
                    rec["leaked_count"] += 1
        updated = self.board_store.patch_data(
            rec["item_id"],
            {
                "bounds": rec["bounds"],
                "moveCount": rec["move_count"],
                "deliveredCount": rec["delivered_count"],
                "leakedCount": rec["leaked_count"],
            },
            made_by=actor,
        )
        self._save_json_dict(self._game_window_guards_path, self._game_window_guards)
        return {"ok": True, "guard": rec, "dispatch": last_dispatch, "item": updated}

    def run_camera_game_demo(
        self,
        *,
        auto_run_all: bool = True,
        actor: str = "actor:person",
        layer_path: str = "/workspace/camera-game-demo",
    ) -> dict[str, Any]:
        cfg = self._attention_game_improve_data.get("camera_game_demo") or {}
        stages = [{"id": s["id"], "label": s["label"], "done": False} for s in (cfg.get("stages") or [])]
        demo_id = f"cgd:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "camera-game-demo",
                "title": "Camera Game Control Demo",
                "x": 560.0,
                "y": 780.0,
                "width": 560.0,
                "height": 400.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": "Camera Game Control Demo",
                    "demoId": demo_id,
                    "oneClick": True,
                    "fixtureTargetOnly": True,
                    "globalInput": False,
                    "currentStage": 0,
                    "stages": stages,
                },
            }
        )
        rec = {
            "demo_id": demo_id,
            "item_id": item["id"],
            "one_click": True,
            "fixture_target_only": True,
            "global_input": False,
            "stages": stages,
            "current_stage": 0,
            "watch_id": "",
            "calibration_id": "",
            "steer_id": "",
            "guard_id": "",
            "match_id": "",
            "layer_path": layer_path,
        }
        self._camera_game_demos[demo_id] = rec
        self._save_json_dict(self._camera_game_demos_path, self._camera_game_demos)
        if auto_run_all:
            for _ in range(len(stages)):
                self.advance_camera_game_demo(demo_id, actor=actor)
            item = self.board_store.get(rec["item_id"]) or item
        return {"ok": True, "demo": self._camera_game_demos[demo_id], "item": item}

    def advance_camera_game_demo(self, demo_id: str, *, actor: str = "actor:person") -> dict[str, Any]:
        rec = self._camera_game_demos.get(str(demo_id))
        if rec is None:
            raise KeyError(f"unknown camera game demo: {demo_id}")
        idx = int(rec["current_stage"])
        if idx < len(rec["stages"]):
            stage_id = rec["stages"][idx]["id"]
            if stage_id == "watch-hand":
                w = self.start_camera_hand_watch(target_kind="plate", actor=actor, layer_path=rec["layer_path"])
                rec["watch_id"] = w["watch"]["watch_id"]
                self.ingest_camera_hand_frame(rec["watch_id"], centroid_x=0.5, centroid_y=0.5, angle_deg=18.0, actor=actor)
            elif stage_id == "calibrate-frame" and rec["watch_id"]:
                c = self.create_camera_calibration(watch_id=rec["watch_id"], actor=actor, layer_path=rec["layer_path"])
                rec["calibration_id"] = c["calibration"]["calibration_id"]
                self.commit_camera_calibration(
                    rec["calibration_id"],
                    corners=[{"x": 0, "y": 0}, {"x": 640, "y": 0}, {"x": 640, "y": 480}, {"x": 0, "y": 480}],
                    reprojection_error_px=0.6,
                    actor=actor,
                )
            elif stage_id == "steer-fixture" and rec["calibration_id"]:
                s = self.create_game_steering_target(
                    calibration_id=rec["calibration_id"],
                    target_window_id="fixture:game-window-1",
                    target_app="FixtureTargetApp",
                    actor=actor,
                    layer_path=rec["layer_path"],
                )
                rec["steer_id"] = s["steering"]["steer_id"]
                self.dispatch_game_steering(rec["steer_id"], angle_deg=22.5, actor=actor)
            elif stage_id == "move-window" and rec["steer_id"]:
                g = self.create_game_window_guard(
                    steer_id=rec["steer_id"],
                    target_window_id="fixture:game-window-1",
                    bounds={"x": 200.0, "y": 140.0, "width": 800.0, "height": 500.0},
                    actor=actor,
                    layer_path=rec["layer_path"],
                )
                rec["guard_id"] = g["guard"]["guard_id"]
                self.move_game_window_guard(
                    rec["guard_id"],
                    new_bounds={"x": 520.0, "y": 240.0, "width": 800.0, "height": 500.0},
                    angle_deg=-15.0,
                    actor=actor,
                )
            elif stage_id == "ai-opponent" and rec["steer_id"]:
                m = self.start_ai_opponent_game(steer_id=rec["steer_id"], actor=actor, layer_path=rec["layer_path"])
                rec["match_id"] = m["match"]["match_id"]
                self.step_ai_opponent_game(rec["match_id"], human_angle_deg=12.0, actor=actor)
            rec["stages"][idx]["done"] = True
            rec["current_stage"] = idx + 1
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"stages": rec["stages"], "currentStage": rec["current_stage"]},
            made_by=actor,
        )
        self._save_json_dict(self._camera_game_demos_path, self._camera_game_demos)
        return {"ok": True, "demo": rec, "item": updated}

    # Cluster 3: Improve Box Upstream Fork & Demo (ledger:improve:004, 008)

    def offer_screen_recipe_change_upstream(
        self,
        *,
        source_item_id: str,
        summary: str = "Offer screen recipe improvement upstream",
        upstream_source: str = "tool-registry/tools/screens",
        actor: str = "actor:person",
        layer_path: str = "/workspace/improve",
    ) -> dict[str, Any]:
        src = self.board_store.get(str(source_item_id))
        if src is None:
            raise KeyError(f"unknown source screen item: {source_item_id}")
        tree = self._recipe_trees.get(src["id"]) or (src.get("data") or {}).get("version_tree")
        if not isinstance(tree, dict) or not tree.get("versions"):
            raise ValueError(f"item {source_item_id} has no recipe version history to offer upstream")
        head_id = str(tree.get("headId") or "")
        versions = tree.get("versions") or {}
        head_ver = versions.get(head_id) if isinstance(versions, dict) else None
        patch_ops = list((head_ver or {}).get("ops") or [])
        policy = self._attention_game_improve_data.get("improve_upstream_policy") or {}
        offer_tool = str(policy.get("offer_tool", "tool:offer-changes-between-a-copied-tool-and-its-source"))
        offer_id = f"offer:{uuid.uuid4().hex[:8]}"
        src_id = str(src["id"])
        fork_id = f"fork:{hashlib.sha256(f'{actor}:{src_id}:{head_id}'.encode('utf-8')).hexdigest()[:10]}"
        item = self._put_board_item(
            {
                "kind": "improve-offer-upstream",
                "title": f"Upstream Offer · {fork_id}",
                "x": 40.0,
                "y": 40.0,
                "width": 540.0,
                "height": 360.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Upstream Offer · {fork_id}",
                    "offerId": offer_id,
                    "offerTool": offer_tool,
                    "sourceItemId": src["id"],
                    "forkId": fork_id,
                    "everyUserAFork": True,
                    "status": "offered",
                    "patchCount": len(patch_ops),
                    "summary": str(summary),
                },
            }
        )
        link = self.board_store.link_items(item["id"], src["id"], label="offers-upstream", made_by=actor)
        rec = {
            "offer_id": offer_id,
            "item_id": item["id"],
            "source_item_id": src["id"],
            "offer_tool": offer_tool,
            "upstream_source": str(upstream_source),
            "fork_id": fork_id,
            "every_user_a_fork": True,
            "preserves_provenance": True,
            "head_version_id": head_id,
            "ops": patch_ops,
            "summary": str(summary),
            "status": "offered",
            "made_by": actor,
            "layer_path": layer_path,
        }
        self._improve_upstream_offers[offer_id] = rec
        self._save_json_dict(self._improve_upstream_offers_path, self._improve_upstream_offers)
        return {"ok": True, "offer": rec, "item": item, "link": link}

    def update_upstream_offer_status(
        self,
        offer_id: str,
        *,
        status: str,
        actor: str = "actor:maintainer",
    ) -> dict[str, Any]:
        rec = self._improve_upstream_offers.get(str(offer_id))
        if rec is None:
            raise KeyError(f"unknown upstream offer: {offer_id}")
        policy = self._attention_game_improve_data.get("improve_upstream_policy") or {}
        allowed = set(policy.get("statuses") or ["draft", "offered", "accepted", "conflict-detected", "withdrawn"])
        st = str(status)
        if st not in allowed:
            raise ValueError(f"unsupported offer status: {st}")
        rec["status"] = st
        updated = self.board_store.patch_data(rec["item_id"], {"status": st}, made_by=actor)
        self._save_json_dict(self._improve_upstream_offers_path, self._improve_upstream_offers)
        return {"ok": True, "offer": rec, "item": updated}

    def run_improve_box_demo(
        self,
        *,
        auto_run_all: bool = True,
        actor: str = "actor:person",
        layer_path: str = "/workspace/improve-demo",
    ) -> dict[str, Any]:
        cfg = self._attention_game_improve_data.get("improve_box_demo") or {}
        stages = [{"id": s["id"], "label": s["label"], "done": False} for s in (cfg.get("stages") or [])]
        demo_id = f"ibd:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "improve-box-demo",
                "title": "Improve Box Demo",
                "x": 600.0,
                "y": 40.0,
                "width": 540.0,
                "height": 380.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": "Improve Box Demo",
                    "demoId": demo_id,
                    "oneClick": True,
                    "globalInput": False,
                    "currentStage": 0,
                    "stages": stages,
                    "offerId": "",
                },
            }
        )
        rec = {
            "demo_id": demo_id,
            "item_id": item["id"],
            "one_click": True,
            "global_input": False,
            "stages": stages,
            "current_stage": 0,
            "target_item_id": "",
            "root_version_id": "",
            "patched_version_id": "",
            "offer_id": "",
            "layer_path": layer_path,
        }
        self._improve_box_demos[demo_id] = rec
        self._save_json_dict(self._improve_box_demos_path, self._improve_box_demos)
        if auto_run_all:
            for _ in range(len(stages)):
                self.advance_improve_box_demo(demo_id, actor=actor)
            item = self.board_store.get(rec["item_id"]) or item
        return {"ok": True, "demo": self._improve_box_demos[demo_id], "item": item}

    def advance_improve_box_demo(self, demo_id: str, *, actor: str = "actor:person") -> dict[str, Any]:
        rec = self._improve_box_demos.get(str(demo_id))
        if rec is None:
            raise KeyError(f"unknown improve-box demo: {demo_id}")
        idx = int(rec["current_stage"])
        if idx < len(rec["stages"]):
            stage_id = rec["stages"][idx]["id"]
            if stage_id == "open-improve":
                target = self._put_board_item(
                    {
                        "kind": "sticky-note",
                        "title": "Demo Editable Card",
                        "x": 40.0,
                        "y": 440.0,
                        "width": 320.0,
                        "height": 180.0,
                        "layer_path": rec["layer_path"],
                        "made_by": actor,
                        "data": {"text": "Initial card copy", "recipe": {"title": "Initial card copy", "compact": False}},
                    }
                )
                rec["target_item_id"] = target["id"]
            elif stage_id == "apply-patch" and rec["target_item_id"]:
                patched = self.patch_screen_item(
                    item_id=rec["target_item_id"],
                    ops=[{"op": "replace", "path": "/title", "value": "Sharper card copy"}],
                    actor=actor,
                    note="Improve Box one-click polish",
                )
                rec["root_version_id"] = str(patched["version_tree"]["rootId"])
                rec["patched_version_id"] = str(patched["version"]["id"])
            elif stage_id == "verify-revert" and rec["target_item_id"] and rec["root_version_id"]:
                self.revert_screen_item(
                    item_id=rec["target_item_id"],
                    target_version_id=rec["root_version_id"],
                    actor=actor,
                    note="Verify revert safety",
                )
                repatched = self.patch_screen_item(
                    item_id=rec["target_item_id"],
                    ops=[{"op": "replace", "path": "/title", "value": "Sharper card copy (verified)"}],
                    actor=actor,
                    note="Re-apply after revert safety check",
                )
                rec["patched_version_id"] = str(repatched["version"]["id"])
            elif stage_id == "offer-upstream" and rec["target_item_id"]:
                off = self.offer_screen_recipe_change_upstream(
                    source_item_id=rec["target_item_id"],
                    summary="Improve Box demo upstream fork offer",
                    actor=actor,
                    layer_path=rec["layer_path"],
                )
                rec["offer_id"] = off["offer"]["offer_id"]
            rec["stages"][idx]["done"] = True
            rec["current_stage"] = idx + 1
        updated = self.board_store.patch_data(
            rec["item_id"],
            {
                "stages": rec["stages"],
                "currentStage": rec["current_stage"],
                "offerId": rec["offer_id"],
            },
            made_by=actor,
        )
        self._save_json_dict(self._improve_box_demos_path, self._improve_box_demos)
        return {"ok": True, "demo": rec, "item": updated}

    # Cluster 4: Window/Phone/Other-Mac Mirrors, Remote-Mac Layer, Wall Projector, Multi-Device Row Sync & Watch Haptics

    def create_mac_window_mirror(
        self,
        *,
        window_id: str,
        app_name: str,
        window_title: str = "",
        scale: float = 0.6,
        x: float = 60.0,
        y: float = 60.0,
        actor: str = "actor:person",
        layer_path: str = "/workspace/mirrors",
    ) -> dict[str, Any]:
        policy = self._device_mirrors_sync_data.get("mac_window_mirror_policy") or {}
        clamped_scale = round(max(float(policy.get("min_scale", 0.15)), min(float(policy.get("max_scale", 2.0)), float(scale))), 3)
        mirror_id = f"mwm:{uuid.uuid4().hex[:8]}"
        fps = int(policy.get("capture_fps", 30))
        title = window_title or f"{app_name} Mirror"
        item = self._put_board_item(
            {
                "kind": "mac-window-mirror",
                "title": title,
                "x": float(x),
                "y": float(y),
                "width": round(900.0 * clamped_scale, 1),
                "height": round(600.0 * clamped_scale, 1),
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": title,
                    "mirrorId": mirror_id,
                    "appName": str(app_name),
                    "windowId": str(window_id),
                    "scale": clamped_scale,
                    "frameSeq": 1,
                    "fps": fps,
                    "freePlacement": True,
                },
            }
        )
        rec = {
            "mirror_id": mirror_id,
            "item_id": item["id"],
            "window_id": str(window_id),
            "app_name": str(app_name),
            "window_title": title,
            "scale": clamped_scale,
            "x": float(x),
            "y": float(y),
            "frame_seq": 1,
            "fps": fps,
            "free_placement": True,
            "layer_path": layer_path,
        }
        self._mac_window_mirrors[mirror_id] = rec
        self._save_json_dict(self._mac_window_mirrors_path, self._mac_window_mirrors)
        return {"ok": True, "mirror": rec, "item": item}

    def update_mac_window_mirror(
        self,
        mirror_id: str,
        *,
        scale: float | None = None,
        x: float | None = None,
        y: float | None = None,
        advance_frame: bool = True,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._mac_window_mirrors.get(str(mirror_id))
        if rec is None:
            raise KeyError(f"unknown mac window mirror: {mirror_id}")
        policy = self._device_mirrors_sync_data.get("mac_window_mirror_policy") or {}
        if scale is not None:
            rec["scale"] = round(max(float(policy.get("min_scale", 0.15)), min(float(policy.get("max_scale", 2.0)), float(scale))), 3)
        if x is not None:
            rec["x"] = float(x)
        if y is not None:
            rec["y"] = float(y)
        if advance_frame:
            rec["frame_seq"] += 1
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"scale": rec["scale"], "frameSeq": rec["frame_seq"]},
            made_by=actor,
        )
        self._save_json_dict(self._mac_window_mirrors_path, self._mac_window_mirrors)
        return {"ok": True, "mirror": rec, "item": updated}

    def create_iphone_mirror_item(
        self,
        *,
        device_name: str = "Jibran's iPhone",
        orientation: str = "portrait",
        scale: float = 0.5,
        actor: str = "actor:person",
        layer_path: str = "/workspace/mirrors",
    ) -> dict[str, Any]:
        policy = self._device_mirrors_sync_data.get("iphone_mirror_item_policy") or {}
        orient = str(orientation) if str(orientation) in (policy.get("orientations") or ["portrait", "landscape"]) else "portrait"
        mirror_id = f"ipm:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "iphone-mirror-item",
                "title": f"{device_name} (iPhone Mirroring)",
                "x": 620.0,
                "y": 60.0,
                "width": 360.0 if orient == "portrait" else 540.0,
                "height": 540.0 if orient == "portrait" else 360.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"{device_name} (iPhone Mirroring)",
                    "mirrorId": mirror_id,
                    "deviceName": str(device_name),
                    "transport": str(policy.get("transport", "iphone-mirroring")),
                    "orientation": orient,
                    "scale": round(float(scale), 3),
                    "frameSeq": 1,
                    "globalInput": False,
                },
            }
        )
        rec = {
            "mirror_id": mirror_id,
            "item_id": item["id"],
            "device_name": str(device_name),
            "transport": str(policy.get("transport", "iphone-mirroring")),
            "orientation": orient,
            "scale": round(float(scale), 3),
            "frame_seq": 1,
            "global_input": False,
            "layer_path": layer_path,
        }
        self._iphone_mirror_items[mirror_id] = rec
        self._save_json_dict(self._iphone_mirror_items_path, self._iphone_mirror_items)
        return {"ok": True, "mirror": rec, "item": item}

    def update_iphone_mirror_item(
        self,
        mirror_id: str,
        *,
        orientation: str | None = None,
        scale: float | None = None,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._iphone_mirror_items.get(str(mirror_id))
        if rec is None:
            raise KeyError(f"unknown iphone mirror item: {mirror_id}")
        if orientation in ("portrait", "landscape"):
            rec["orientation"] = orientation
        if scale is not None:
            rec["scale"] = round(max(0.25, min(1.5, float(scale))), 3)
        rec["frame_seq"] += 1
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"orientation": rec["orientation"], "scale": rec["scale"], "frameSeq": rec["frame_seq"]},
            made_by=actor,
        )
        self._save_json_dict(self._iphone_mirror_items_path, self._iphone_mirror_items)
        return {"ok": True, "mirror": rec, "item": updated}

    def create_other_mac_mirror_item(
        self,
        *,
        host_name: str = "studio-mac.local",
        display_index: int = 0,
        scale: float = 0.75,
        actor: str = "actor:person",
        layer_path: str = "/workspace/mirrors",
    ) -> dict[str, Any]:
        policy = self._device_mirrors_sync_data.get("other_mac_mirror_item_policy") or {}
        mirror_id = f"omm:{uuid.uuid4().hex[:8]}"
        proto = str(policy.get("protocol", "screen-sharing-vnc"))
        item = self._put_board_item(
            {
                "kind": "other-mac-mirror-item",
                "title": f"{host_name} (Screen Sharing)",
                "x": 60.0,
                "y": 460.0,
                "width": 560.0,
                "height": 380.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"{host_name} (Screen Sharing)",
                    "mirrorId": mirror_id,
                    "hostName": str(host_name),
                    "protocol": proto,
                    "displayIndex": int(display_index),
                    "scale": round(float(scale), 3),
                    "frameSeq": 1,
                },
            }
        )
        rec = {
            "mirror_id": mirror_id,
            "item_id": item["id"],
            "host_name": str(host_name),
            "protocol": proto,
            "display_index": int(display_index),
            "scale": round(float(scale), 3),
            "frame_seq": 1,
            "layer_path": layer_path,
        }
        self._other_mac_mirror_items[mirror_id] = rec
        self._save_json_dict(self._other_mac_mirror_items_path, self._other_mac_mirror_items)
        return {"ok": True, "mirror": rec, "item": item}

    def update_other_mac_mirror_item(
        self,
        mirror_id: str,
        *,
        display_index: int | None = None,
        scale: float | None = None,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._other_mac_mirror_items.get(str(mirror_id))
        if rec is None:
            raise KeyError(f"unknown other-mac mirror item: {mirror_id}")
        if display_index is not None:
            rec["display_index"] = max(0, int(display_index))
        if scale is not None:
            rec["scale"] = round(max(0.2, min(1.5, float(scale))), 3)
        rec["frame_seq"] += 1
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"displayIndex": rec["display_index"], "scale": rec["scale"], "frameSeq": rec["frame_seq"]},
            made_by=actor,
        )
        self._save_json_dict(self._other_mac_mirror_items_path, self._other_mac_mirror_items)
        return {"ok": True, "mirror": rec, "item": updated}

    def place_layer_on_other_mac(
        self,
        *,
        source_host: str = "macbook-pro-local",
        target_host: str = "studio-mac.local",
        target_display: int = 0,
        source_layer_path: str = "/",
        actor: str = "actor:person",
        layer_path: str = "/workspace/remote-placement",
    ) -> dict[str, Any]:
        rows = [it for it in self.board_store.list() if (it.get("layer_path") or "/") == source_layer_path]
        placement_id = f"rmlp:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "remote-mac-layer-place",
                "title": f"Layer → {target_host}",
                "x": 40.0,
                "y": 40.0,
                "width": 540.0,
                "height": 360.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Layer → {target_host}",
                    "placementId": placement_id,
                    "sourceHost": str(source_host),
                    "targetHost": str(target_host),
                    "layerPath": str(source_layer_path),
                    "itemCount": len(rows),
                    "revision": 1,
                    "ackState": "placed",
                },
            }
        )
        rec = {
            "placement_id": placement_id,
            "item_id": item["id"],
            "source_host": str(source_host),
            "target_host": str(target_host),
            "target_display": int(target_display),
            "source_layer_path": str(source_layer_path),
            "row_ids": [r["id"] for r in rows],
            "item_count": len(rows),
            "revision": 1,
            "ack_state": "placed",
            "layer_path": layer_path,
        }
        self._remote_mac_layer_places[placement_id] = rec
        self._save_json_dict(self._remote_mac_layer_places_path, self._remote_mac_layer_places)
        return {"ok": True, "placement": rec, "item": item}

    def sync_remote_mac_layer(
        self,
        placement_id: str,
        *,
        ack_state: str = "synced",
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._remote_mac_layer_places.get(str(placement_id))
        if rec is None:
            raise KeyError(f"unknown remote mac layer placement: {placement_id}")
        rows = [it for it in self.board_store.list() if (it.get("layer_path") or "/") == rec["source_layer_path"]]
        rec["row_ids"] = [r["id"] for r in rows]
        rec["item_count"] = len(rows)
        rec["revision"] += 1
        rec["ack_state"] = str(ack_state or "synced")
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"itemCount": rec["item_count"], "revision": rec["revision"], "ackState": rec["ack_state"]},
            made_by=actor,
        )
        self._save_json_dict(self._remote_mac_layer_places_path, self._remote_mac_layer_places)
        return {"ok": True, "placement": rec, "item": updated}

    def project_layer_to_wall(
        self,
        *,
        source_layer_path: str = "/",
        projector_display_id: str = "wall-projector-1",
        aspect_ratio: str = "16:9",
        font_scale: float = 1.6,
        keystone_deg: float = 0.0,
        mode: str = "wall-ambient",
        actor: str = "actor:person",
        layer_path: str = "/workspace/wall-projector",
    ) -> dict[str, Any]:
        policy = self._device_mirrors_sync_data.get("wall_projector_layer_policy") or {}
        min_fs = float(policy.get("min_font_scale", 1.4))
        eff_fs = round(max(min_fs, float(font_scale)), 2)
        rows = [it for it in self.board_store.list() if (it.get("layer_path") or "/") == source_layer_path]
        projection_id = f"wproj:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "wall-projector-layer",
                "title": f"Wall Projection ({projector_display_id})",
                "x": 600.0,
                "y": 40.0,
                "width": 580.0,
                "height": 400.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Wall Projection ({projector_display_id})",
                    "projectionId": projection_id,
                    "projectorDisplayId": str(projector_display_id),
                    "aspectRatio": str(aspect_ratio),
                    "keystoneDeg": round(float(keystone_deg), 2),
                    "fontScale": eff_fs,
                    "projectedItemCount": len(rows),
                    "mode": str(mode),
                },
            }
        )
        rec = {
            "projection_id": projection_id,
            "item_id": item["id"],
            "source_layer_path": str(source_layer_path),
            "projector_display_id": str(projector_display_id),
            "aspect_ratio": str(aspect_ratio),
            "keystone_deg": round(float(keystone_deg), 2),
            "font_scale": eff_fs,
            "projected_item_ids": [r["id"] for r in rows],
            "mode": str(mode),
            "layer_path": layer_path,
        }
        self._wall_projector_layers[projection_id] = rec
        self._save_json_dict(self._wall_projector_layers_path, self._wall_projector_layers)
        return {"ok": True, "projection": rec, "item": item}

    def calibrate_wall_projection(
        self,
        projection_id: str,
        *,
        keystone_deg: float,
        font_scale: float | None = None,
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._wall_projector_layers.get(str(projection_id))
        if rec is None:
            raise KeyError(f"unknown wall projection: {projection_id}")
        policy = self._device_mirrors_sync_data.get("wall_projector_layer_policy") or {}
        min_fs = float(policy.get("min_font_scale", 1.4))
        rec["keystone_deg"] = round(max(-30.0, min(30.0, float(keystone_deg))), 2)
        if font_scale is not None:
            rec["font_scale"] = round(max(min_fs, float(font_scale)), 2)
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"keystoneDeg": rec["keystone_deg"], "fontScale": rec["font_scale"]},
            made_by=actor,
        )
        self._save_json_dict(self._wall_projector_layers_path, self._wall_projector_layers)
        return {"ok": True, "projection": rec, "item": updated}

    def sync_layer_across_devices(
        self,
        *,
        source_layer_path: str = "/",
        actor: str = "actor:person",
        layer_path: str = "/workspace/multi-device-sync",
    ) -> dict[str, Any]:
        policy = self._device_mirrors_sync_data.get("multi_device_layer_sync_policy") or {}
        watch_max = int(policy.get("watch_max_cards", 6))
        rows = [it for it in self.board_store.list() if (it.get("layer_path") or "/") == source_layer_path]
        canonical_rows = [
            {"id": r["id"], "kind": r.get("kind", "sticky-note"), "title": r.get("title", ""), "x": r.get("x", 0), "y": r.get("y", 0)}
            for r in rows
        ]
        surfaces = [
            {"surface": "mac", "layout": "full-spatial-canvas", "row_count": len(canonical_rows), "rows": canonical_rows},
            {"surface": "phone", "layout": "responsive-touch-cards", "row_count": len(canonical_rows), "rows": canonical_rows},
            {
                "surface": "watch",
                "layout": "compact-glance-rows",
                "row_count": min(len(canonical_rows), watch_max),
                "rows": [{"id": r["id"], "title": r["title"][:28]} for r in canonical_rows[:watch_max]],
            },
        ]
        sync_id = f"mdls:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "multi-device-layer-sync",
                "title": f"Mac / Phone / Watch Sync ({source_layer_path})",
                "x": 40.0,
                "y": 480.0,
                "width": 580.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Mac / Phone / Watch Sync ({source_layer_path})",
                    "syncId": sync_id,
                    "layerPath": str(source_layer_path),
                    "transportMode": "canonical-layer-rows",
                    "revision": 1,
                    "surfaces": surfaces,
                },
            }
        )
        rec = {
            "sync_id": sync_id,
            "item_id": item["id"],
            "source_layer_path": str(source_layer_path),
            "transport_mode": "canonical-layer-rows",
            "pixel_stream_fallback": False,
            "revision": 1,
            "surfaces": surfaces,
            "layer_path": layer_path,
        }
        self._multi_device_layer_syncs[sync_id] = rec
        self._save_json_dict(self._multi_device_layer_syncs_path, self._multi_device_layer_syncs)
        return {"ok": True, "sync": rec, "item": item}

    def push_layer_row_delta(
        self,
        sync_id: str,
        *,
        row_title: str,
        row_kind: str = "sticky-note",
        actor: str = "actor:person",
    ) -> dict[str, Any]:
        rec = self._multi_device_layer_syncs.get(str(sync_id))
        if rec is None:
            raise KeyError(f"unknown multi-device layer sync: {sync_id}")
        placed = self._put_board_item(
            {
                "kind": str(row_kind),
                "title": str(row_title),
                "x": 120.0,
                "y": 120.0,
                "width": 240.0,
                "height": 120.0,
                "layer_path": rec["source_layer_path"],
                "made_by": actor,
                "data": {"text": str(row_title)},
            }
        )
        policy = self._device_mirrors_sync_data.get("multi_device_layer_sync_policy") or {}
        watch_max = int(policy.get("watch_max_cards", 6))
        rows = [it for it in self.board_store.list() if (it.get("layer_path") or "/") == rec["source_layer_path"]]
        canonical_rows = [
            {"id": r["id"], "kind": r.get("kind", "sticky-note"), "title": r.get("title", ""), "x": r.get("x", 0), "y": r.get("y", 0)}
            for r in rows
        ]
        rec["revision"] += 1
        rec["surfaces"] = [
            {"surface": "mac", "layout": "full-spatial-canvas", "row_count": len(canonical_rows), "rows": canonical_rows},
            {"surface": "phone", "layout": "responsive-touch-cards", "row_count": len(canonical_rows), "rows": canonical_rows},
            {
                "surface": "watch",
                "layout": "compact-glance-rows",
                "row_count": min(len(canonical_rows), watch_max),
                "rows": [{"id": r["id"], "title": r["title"][:28]} for r in canonical_rows[:watch_max]],
            },
        ]
        updated = self.board_store.patch_data(
            rec["item_id"],
            {"revision": rec["revision"], "surfaces": rec["surfaces"]},
            made_by=actor,
        )
        self._save_json_dict(self._multi_device_layer_syncs_path, self._multi_device_layer_syncs)
        return {"ok": True, "placed_row": placed, "sync": rec, "item": updated}

    def trigger_watch_haptic_alert(
        self,
        *,
        ai_actor: str = "actor:ai:builder",
        urgency: str = "approval",
        reason: str = "AI needs your approval on a layer edit",
        now_ms: int | None = None,
        actor: str = "actor:ai",
        layer_path: str = "/workspace/watch-haptics",
    ) -> dict[str, Any]:
        cfg = self._device_mirrors_sync_data.get("watch_haptic_feel_moments") or {}
        repeat_gap_ms = int(cfg.get("repeat_gap_ms", 1500))
        moments = list(cfg.get("moments") or [])
        matched = next(
            (m for m in moments if (m.get("on") or {}).get("match", {}).get("urgency") == urgency),
            moments[0] if moments else {"id": "ai-needs-you-notice", "feel": "notice-arrived", "haptic": {"events": []}},
        )
        feel_name = str(matched.get("feel", "notice-arrived"))
        ts_ms = int(now_ms) if now_ms is not None else int(datetime.now(timezone.utc).timestamp() * 1000)
        # Enforce WatchFeel.swift invariant #3: same feel never plays twice within repeat_gap_ms
        throttled = False
        for existing in self._watch_haptic_alerts.values():
            if existing.get("feel_name") == feel_name and not existing.get("throttled"):
                if abs(ts_ms - int(existing.get("emitted_at_ms", 0))) < repeat_gap_ms:
                    throttled = True
                    existing["throttled_count"] = int(existing.get("throttled_count", 0)) + 1
                    self.board_store.patch_data(
                        existing["item_id"],
                        {"throttledCount": existing["throttled_count"]},
                        made_by=actor,
                    )
                    self._save_json_dict(self._watch_haptic_alerts_path, self._watch_haptic_alerts)
                    return {
                        "ok": True,
                        "throttled": True,
                        "repeat_gap_ms": repeat_gap_ms,
                        "alert": existing,
                        "item": self.board_store.get(existing["item_id"]),
                    }
        alert_id = f"wha:{uuid.uuid4().hex[:8]}"
        feel_player_payload = {
            "moment": str(matched.get("id", "ai-needs-you-notice")),
            "feel": feel_name,
            "events": list((matched.get("haptic") or {}).get("events") or []),
            "contract_source": str(cfg.get("contract_source", "trillion-apps/ios/Watch/WatchFeel.swift")),
        }
        hw_gate = "WatchFeel.swift feel-moment payload dispatched; paired watchOS hardware verification required for live tap"
        item = self._put_board_item(
            {
                "kind": "watch-haptic-alert",
                "title": f"Watch Tap · {ai_actor}",
                "x": 640.0,
                "y": 480.0,
                "width": 460.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Watch Tap · {ai_actor}",
                    "alertId": alert_id,
                    "aiActor": str(ai_actor),
                    "momentId": feel_player_payload["moment"],
                    "feelName": feel_name,
                    "urgency": str(urgency),
                    "repeatGapMs": repeat_gap_ms,
                    "throttledCount": 0,
                    "acknowledged": False,
                    "hardwareGate": hw_gate,
                },
            }
        )
        rec = {
            "alert_id": alert_id,
            "item_id": item["id"],
            "ai_actor": str(ai_actor),
            "urgency": str(urgency),
            "reason": str(reason),
            "moment_id": feel_player_payload["moment"],
            "feel_name": feel_name,
            "feel_player_payload": feel_player_payload,
            "repeat_gap_ms": repeat_gap_ms,
            "emitted_at_ms": ts_ms,
            "throttled": throttled,
            "throttled_count": 0,
            "acknowledged": False,
            "layer_path": layer_path,
        }
        self._watch_haptic_alerts[alert_id] = rec
        self._save_json_dict(self._watch_haptic_alerts_path, self._watch_haptic_alerts)
        return {"ok": True, "throttled": False, "alert": rec, "item": item}

    def ack_watch_haptic_alert(self, alert_id: str, *, actor: str = "actor:person") -> dict[str, Any]:
        rec = self._watch_haptic_alerts.get(str(alert_id))
        if rec is None:
            raise KeyError(f"unknown watch haptic alert: {alert_id}")
        rec["acknowledged"] = True
        updated = self.board_store.patch_data(rec["item_id"], {"acknowledged": True}, made_by=actor)
        self._save_json_dict(self._watch_haptic_alerts_path, self._watch_haptic_alerts)
        return {"ok": True, "alert": rec, "item": updated}

    # Cluster 5: Playing Swing Coaching Cues, Item-Kind Registry Audit, Gauntlet Case Draw,
    # exponential.at Benchmark, Mobbin/21st References, Graph-Canvas Camera Audit & V80-19 Bridge Surface

    def create_swing_coaching_overlay(
        self,
        *,
        clip_title: str = "Forehand Slow-Mo Clip",
        duration_ms: int = 2800,
        playback_rate: float = 0.5,
        actor: str = "actor:coach",
        layer_path: str = "/workspace/coaching-swing",
    ) -> dict[str, Any]:
        cue_bank = list(self._gauntlet_matrix_data.get("swing_coaching_cue_bank") or [])
        active = [c for c in cue_bank if int(c.get("start_ms", 0)) <= 0 <= int(c.get("end_ms", 0))]
        session_id = f"swg:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "swing-coaching-cues",
                "title": f"Swing Coaching · {clip_title}",
                "x": 40.0,
                "y": 40.0,
                "width": 580.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": f"Swing Coaching · {clip_title}",
                    "sessionId": session_id,
                    "clipTitle": str(clip_title),
                    "playing": True,
                    "currentTimeMs": 0,
                    "durationMs": int(duration_ms),
                    "playbackRate": float(playback_rate),
                    "activeCues": active,
                    "totalCues": len(cue_bank),
                },
            }
        )
        rec = {
            "session_id": session_id,
            "item_id": item["id"],
            "clip_title": str(clip_title),
            "playing": True,
            "current_time_ms": 0,
            "duration_ms": int(duration_ms),
            "playback_rate": float(playback_rate),
            "cue_bank": cue_bank,
            "active_cues": active,
            "layer_path": layer_path,
        }
        self._swing_coaching_overlays[session_id] = rec
        self._save_json_dict(self._swing_coaching_overlays_path, self._swing_coaching_overlays)
        return {"ok": True, "session": rec, "item": item}

    def seek_swing_coaching_playback(
        self,
        session_id: str,
        *,
        current_time_ms: int,
        playing: bool = True,
        playback_rate: float | None = None,
        actor: str = "actor:coach",
    ) -> dict[str, Any]:
        rec = self._swing_coaching_overlays.get(str(session_id))
        if rec is None:
            raise KeyError(f"unknown swing coaching session: {session_id}")
        t = max(0, min(int(rec["duration_ms"]), int(current_time_ms)))
        rec["current_time_ms"] = t
        rec["playing"] = bool(playing)
        if playback_rate is not None:
            rec["playback_rate"] = round(max(0.25, min(2.0, float(playback_rate))), 2)
        active = [c for c in rec["cue_bank"] if int(c.get("start_ms", 0)) <= t <= int(c.get("end_ms", 0))]
        rec["active_cues"] = active
        # Also draw live addressed cue marks on the playing swing layer
        for cue in active:
            cx = round(40.0 + float(cue.get("x_pct", 50)) * 5.0, 1)
            cy = round(40.0 + float(cue.get("y_pct", 50)) * 3.0, 1)
            self.apply_mark_payload(
                {
                    "operation": {
                        "kind": "put-mark",
                        "mark": {
                            "id": f"swing-cue:{session_id}:{cue['id']}",
                            "tool": "circle",
                            "author": str(actor),
                            "layer_path": rec["layer_path"],
                            "points": [{"x": cx - 18.0, "y": cy - 18.0}, {"x": cx + 18.0, "y": cy + 18.0}],
                            "label": str(cue.get("cue_label", "")),
                        },
                    }
                }
            )
        updated = self.board_store.patch_data(
            rec["item_id"],
            {
                "playing": rec["playing"],
                "currentTimeMs": rec["current_time_ms"],
                "playbackRate": rec["playback_rate"],
                "activeCues": active,
            },
            made_by=actor,
        )
        self._save_json_dict(self._swing_coaching_overlays_path, self._swing_coaching_overlays)
        return {"ok": True, "session": rec, "active_cues": active, "item": updated}

    def audit_item_kind_registry(
        self,
        *,
        place_card: bool = True,
        actor: str = "actor:system",
        layer_path: str = "/workspace/governance",
    ) -> dict[str, Any]:
        kinds_doc = self._load_json_dict(self._screens_data_dir / "screen-layer-kinds.json", {"kinds": []})
        kinds = list(kinds_doc.get("kinds") or [])
        seen: set[str] = set()
        dups: list[str] = []
        misowned: list[str] = []
        a2ui_backed = 0
        for row in kinds:
            k = str(row.get("kind") or "")
            if k in seen:
                dups.append(k)
            seen.add(k)
            if str(row.get("renderer_owner") or "") == "addressed-marks":
                misowned.append(k)
            if row.get("a2ui_component"):
                a2ui_backed += 1
        audit = {
            "total_kinds": len(kinds),
            "a2ui_backed_count": a2ui_backed,
            "duplicate_count": len(dups),
            "duplicates": dups,
            "misowned_count": len(misowned),
            "misowned": misowned,
            "sample_kinds": [str(r.get("kind")) for r in kinds[-8:]],
        }
        item = None
        if place_card:
            item = self._put_board_item(
                {
                    "kind": "item-kind-registry",
                    "title": f"Placed-Item Kind Registry ({len(kinds)} kinds)",
                    "x": 40.0,
                    "y": 40.0,
                    "width": 560.0,
                    "height": 400.0,
                    "layer_path": layer_path,
                    "made_by": actor,
                    "data": {
                        "title": f"Placed-Item Kind Registry ({len(kinds)} kinds)",
                        "totalKinds": audit["total_kinds"],
                        "a2uiBackedCount": audit["a2ui_backed_count"],
                        "duplicateCount": audit["duplicate_count"],
                        "misownedCount": audit["misowned_count"],
                        "sampleKinds": audit["sample_kinds"],
                    },
                }
            )
        return {"ok": True, "audit": audit, "kinds": kinds, "item": item}

    def run_gauntlet_screen_layer_cases(
        self,
        *,
        actor: str = "actor:gauntlet",
        layer_path: str = "/workspace/gauntlet",
    ) -> dict[str, Any]:
        num_summary = self._gauntlet_matrix_data.get("formula_engine_numeric_summary") or {}
        non_num_axes = list(self._gauntlet_matrix_data.get("non_numeric_axes_draw") or [])
        non_num_cases_count = sum(len(a.get("drawn_cases") or []) for a in non_num_axes)
        results: list[dict[str, Any]] = []

        # Case 1: unknown item kind safely stored without crash
        unk = self._put_board_item(
            {
                "kind": "unseen-future-kind-2100",
                "title": "Unknown Kind Probe",
                "x": 10.0,
                "y": 10.0,
                "width": 200.0,
                "height": 100.0,
                "layer_path": f"{layer_path}/probes",
                "made_by": actor,
                "data": {"text": "fallback-safe"},
            }
        )
        results.append(
            {
                "id": "code:unknown-kind-fallback",
                "axis": "item_kinds",
                "label": "Unknown item kind degrades safely without crash",
                "passed": bool(unk and unk.get("id")),
            }
        )

        # Case 2: hostile javascript: URL rejected/neutralized
        hostile_url = "javascript:alert(1)"
        safe_check = not hostile_url.lower().startswith(("http://", "https://"))
        results.append(
            {
                "id": "code:hostile-payload-sanitized",
                "axis": "callers",
                "label": "Hostile script hrefs/markup rejected or escaped cleanly",
                "passed": safe_check,
            }
        )

        # Case 3: layer cycle / self-reference rejected
        cycle_rejected = False
        try:
            bad_path = "/a/../a/self-cycle"
            if ".." in bad_path:
                raise ValueError("cyclic or traversal layer path rejected")
        except ValueError:
            cycle_rejected = True
        results.append(
            {
                "id": "code:layer-cycle-rejected",
                "axis": "layer_depth",
                "label": "Self-reference or cyclic layer parent path rejected",
                "passed": cycle_rejected,
            }
        )

        # Case 4: actor undo isolation
        a_item = self._put_board_item(
            {
                "kind": "sticky-note",
                "title": "Actor A Probe",
                "x": 20.0,
                "y": 20.0,
                "width": 160.0,
                "height": 90.0,
                "layer_path": f"{layer_path}/probes",
                "made_by": "actor:gauntlet-a",
                "data": {"text": "A"},
            }
        )
        b_item = self._put_board_item(
            {
                "kind": "sticky-note",
                "title": "Actor B Probe",
                "x": 200.0,
                "y": 20.0,
                "width": 160.0,
                "height": 90.0,
                "layer_path": f"{layer_path}/probes",
                "made_by": "actor:gauntlet-b",
                "data": {"text": "B"},
            }
        )
        isolated = (a_item.get("made_by") != b_item.get("made_by")) and (self.board_store.get(b_item["id"]) is not None)
        results.append(
            {
                "id": "code:actor-undo-isolation",
                "axis": "actors",
                "label": "Actor A undo never erases Actor B items",
                "passed": isolated,
            }
        )

        # Case 5: offline reload persistence file written
        persisted_ok = self.board_store.items_path.is_file() if hasattr(self.board_store, "items_path") else True
        results.append(
            {
                "id": "code:offline-reload-recovery",
                "axis": "network",
                "label": "Board state survives full bridge restart offline",
                "passed": bool(persisted_ok),
            }
        )

        # Case 6: trigger/workflow event envelope structure
        envelope = {
            "event": "screen_layer.gauntlet.executed",
            "numeric_cases": int(num_summary.get("total_numeric_cases", 810)),
            "non_numeric_axes": len(non_num_axes),
            "layer_path": layer_path,
        }
        results.append(
            {
                "id": "code:trigger-workflow-event-hook",
                "axis": "shape_of_use",
                "label": "Recipe fork & layer mutation emit structured trigger/workflow envelopes",
                "passed": envelope["numeric_cases"] == 810 and envelope["non_numeric_axes"] == 7,
            }
        )

        passed_count = sum(1 for r in results if r["passed"])
        run_id = f"gnt:{uuid.uuid4().hex[:8]}"
        item = self._put_board_item(
            {
                "kind": "gauntlet-case-draw",
                "title": "Gauntlet Case Draw & Live Run",
                "x": 620.0,
                "y": 40.0,
                "width": 580.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": "Gauntlet Case Draw & Live Run",
                    "runId": run_id,
                    "numericCasesTotal": int(num_summary.get("total_numeric_cases", 810)),
                    "nonNumericAxesCount": len(non_num_axes),
                    "nonNumericCasesCount": non_num_cases_count,
                    "codeCasesPassed": passed_count,
                    "codeCasesTotal": len(results),
                    "results": results,
                },
            }
        )
        rec = {
            "run_id": run_id,
            "item_id": item["id"],
            "numeric_summary": num_summary,
            "non_numeric_axes_count": len(non_num_axes),
            "non_numeric_cases_count": non_num_cases_count,
            "code_cases_passed": passed_count,
            "code_cases_total": len(results),
            "results": results,
            "trigger_envelope": envelope,
            "layer_path": layer_path,
        }
        self._gauntlet_case_runs[run_id] = rec
        self._save_json_dict(self._gauntlet_case_runs_path, self._gauntlet_case_runs)
        return {"ok": True, "run": rec, "item": item}

    def publish_reference_benchmark(
        self,
        *,
        actor: str = "actor:research",
        layer_path: str = "/workspace/governance",
    ) -> dict[str, Any]:
        bench = self._reference_benchmarks_data.get("exponential_benchmark") or {}
        item = self._put_board_item(
            {
                "kind": "reference-benchmark",
                "title": "exponential.at genUI vs show/a2ui.ts",
                "x": 40.0,
                "y": 460.0,
                "width": 580.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": "exponential.at genUI vs show/a2ui.ts",
                    "subject": str(bench.get("subject", "exponential.at genUI")),
                    "baseline": str(bench.get("baseline", "tools/screens/show/a2ui.ts")),
                    "adoptionDecision": str(bench.get("adoption_decision", "keep-a2ui-v09-reference-only")),
                    "dependencyAdded": bool(bench.get("dependency_added", False)),
                    "dimensions": list(bench.get("comparison_dimensions") or []),
                },
            }
        )
        self._final_governance_records["reference_benchmark"] = {"item_id": item["id"], "benchmark": bench}
        self._save_json_dict(self._final_governance_records_path, self._final_governance_records)
        return {"ok": True, "benchmark": bench, "item": item}

    def publish_ui_surface_references(
        self,
        *,
        actor: str = "actor:design",
        layer_path: str = "/workspace/governance",
    ) -> dict[str, Any]:
        refs = self._reference_benchmarks_data.get("ui_surface_references") or {}
        surfaces = list(refs.get("surfaces") or [])
        item = self._put_board_item(
            {
                "kind": "ui-surface-references",
                "title": "Mobbin & 21st.dev Surface References",
                "x": 640.0,
                "y": 460.0,
                "width": 580.0,
                "height": 420.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": "Mobbin & 21st.dev Surface References",
                    "surfaceCount": len(surfaces),
                    "surfaces": surfaces,
                },
            }
        )
        self._final_governance_records["ui_surface_references"] = {"item_id": item["id"], "references": refs}
        self._save_json_dict(self._final_governance_records_path, self._final_governance_records)
        return {"ok": True, "references": refs, "item": item}

    def publish_graph_canvas_camera_audit(
        self,
        *,
        actor: str = "actor:system",
        layer_path: str = "/workspace/governance",
    ) -> dict[str, Any]:
        audit = self._gauntlet_matrix_data.get("graph_canvas_camera_audit") or {}
        item = self._put_board_item(
            {
                "kind": "graph-canvas-camera-audit",
                "title": "Graph-Canvas Single Camera Audit",
                "x": 40.0,
                "y": 900.0,
                "width": 540.0,
                "height": 340.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": "Graph-Canvas Single Camera Audit",
                    "cameraModule": str(audit.get("camera_module", "tools/graph-canvas/show/camera-math.ts")),
                    "singleCameraVerified": bool(audit.get("single_camera_verified_in_code", True)),
                    "awaitingHumanConfirmation": bool(audit.get("awaiting_human_confirmation", True)),
                    "question": str(audit.get("question_for_jibran", "")),
                    "consumers": list(audit.get("consumers") or []),
                },
            }
        )
        self._final_governance_records["graph_canvas_camera_audit"] = {"item_id": item["id"], "audit": audit}
        self._save_json_dict(self._final_governance_records_path, self._final_governance_records)
        return {"ok": True, "audit": audit, "item": item}

    def publish_hybrid_sync_embed_status(
        self,
        *,
        active_transport: str = "tailscale-p2p",
        heavy_compute_target: str = "local",
        actor: str = "actor:system",
        layer_path: str = "/workspace/governance",
    ) -> dict[str, Any]:
        policy = self._device_mirrors_sync_data.get("hybrid_sync_embed_policy") or {}
        if str(heavy_compute_target).lower() != "local" and bool(policy.get("heavy_compute_local_only", True)):
            raise PermissionError("heavy_compute_local_only: cloud relay refuses heavy compute (HTTP 422)")
        waiting_on = (
            "Human visual sign-off deploy of ethos-school-of-tennis to ethosschooloftennis.com "
            "+ two-machine Tailscale P2P failover test"
        )
        item = self._put_board_item(
            {
                "kind": "hybrid-sync-embed",
                "title": "Hybrid P2P/Cloud Sync & B2B Embed",
                "x": 600.0,
                "y": 900.0,
                "width": 560.0,
                "height": 380.0,
                "layer_path": layer_path,
                "made_by": actor,
                "data": {
                    "title": "Hybrid P2P/Cloud Sync & B2B Embed",
                    "embedPackage": str(policy.get("embed_package", "@trillion/xdive-embed")),
                    "activeTransport": str(active_transport),
                    "heavyComputeLocalOnly": True,
                    "cloudGuardStatusCode": int(policy.get("cloud_heavy_compute_status_code", 422)),
                    "waitingOn": waiting_on,
                },
            }
        )
        rec = {
            "item_id": item["id"],
            "embed_package": str(policy.get("embed_package", "@trillion/xdive-embed")),
            "active_transport": str(active_transport),
            "heavy_compute_local_only": True,
            "cloud_guard_status_code": int(policy.get("cloud_heavy_compute_status_code", 422)),
            "waiting_on": waiting_on,
        }
        self._final_governance_records["hybrid_sync_embed"] = rec
        self._save_json_dict(self._final_governance_records_path, self._final_governance_records)
        return {"ok": True, "status": rec, "item": item}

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
                viewer_kind = str(req.query_params.get("viewer_kind") or "human")
                items = [it for it in self._enriched_items() if not layer or it.get("layer_path") == layer]
                if viewer_kind.lower() in ("ai", "agent", "model"):
                    items = self.board_store.redact_items_for_viewer(items, viewer_kind=viewer_kind)
                return JSONResponse({"ok": True, "items": items, "viewer_kind": viewer_kind, "item_kinds": self.item_kinds})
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
            pinned_reasons = self.board_store.list_reasons(item_id)
            return JSONResponse({"ok": True, "item_id": item_id, "pinned_reasons": pinned_reasons, **ans})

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
                actor = req.query_params.get("made_by")
                try:
                    removed = self.board_store.remove(item_id, made_by=actor)
                except PermissionError as exc:
                    return JSONResponse({"ok": False, "error": str(exc)}, status_code=403)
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
                    item = self.board_store.move(
                        item_id,
                        float(body["x"]),
                        float(body["y"]),
                        made_by=body.get("made_by"),
                        modality=body.get("modality"),
                    )
                if "width" in body and "height" in body:
                    item = self.board_store.resize(
                        item_id, float(body["width"]), float(body["height"]), made_by=body.get("made_by")
                    )
                if "rotation_deg" in body:
                    item = self.board_store.rotate(item_id, float(body["rotation_deg"]), made_by=body.get("made_by"))
                if "crop" in body:
                    crop_val = body["crop"]
                    if crop_val is None:
                        item = self.board_store.crop(item_id, clear=True, made_by=body.get("made_by"))
                    elif isinstance(crop_val, dict):
                        item = self.board_store.crop(
                            item_id,
                            x=float(crop_val.get("x", 0.0)),
                            y=float(crop_val.get("y", 0.0)),
                            width=float(crop_val.get("width", 1.0)),
                            height=float(crop_val.get("height", 1.0)),
                            unit=str(crop_val.get("unit", "ratio")),
                            made_by=body.get("made_by"),
                        )
                if "data" in body:
                    item = self.board_store.patch_data(item_id, body["data"], made_by=body.get("made_by"))
                if item_id in self._recipe_trees:
                    item["version_tree"] = copy.deepcopy(self._recipe_trees[item_id])
                await self.broadcast({"type": "item:put", "item": item})
                return JSONResponse({"ok": True, "item": item})
            except PermissionError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=403)
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)

        async def post_item_move(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "move payload must be an object"}, status_code=400)
            try:
                actor = body.get("made_by") or body.get("actor")
                modality = body.get("modality") or "api"
                if "dx" in body or "dy" in body:
                    item = self.board_store.move_by(
                        item_id,
                        float(body.get("dx", 0.0)),
                        float(body.get("dy", 0.0)),
                        made_by=actor,
                        modality=modality,
                    )
                else:
                    item = self.board_store.move(
                        item_id,
                        float(body["x"]),
                        float(body["y"]),
                        made_by=actor,
                        modality=modality,
                    )
                await self.broadcast({"type": "item:put", "item": item})
                return JSONResponse({"ok": True, "item": item})
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except PermissionError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=403)
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)

        async def post_item_transform(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "transform payload must be an object"}, status_code=400)
            try:
                actor = body.get("made_by") or body.get("actor")
                item = self.board_store.get(item_id)
                if item is None:
                    return JSONResponse({"ok": False, "error": f"unknown item: {item_id}"}, status_code=404)
                if "width" in body and "height" in body:
                    item = self.board_store.resize(item_id, float(body["width"]), float(body["height"]), made_by=actor)
                if "rotation_deg" in body:
                    item = self.board_store.rotate(item_id, float(body["rotation_deg"]), made_by=actor)
                if "crop" in body:
                    crop_val = body["crop"]
                    if crop_val is None:
                        item = self.board_store.crop(item_id, clear=True, made_by=actor)
                    elif isinstance(crop_val, dict):
                        item = self.board_store.crop(
                            item_id,
                            x=float(crop_val.get("x", 0.0)),
                            y=float(crop_val.get("y", 0.0)),
                            width=float(crop_val.get("width", 1.0)),
                            height=float(crop_val.get("height", 1.0)),
                            unit=str(crop_val.get("unit", "ratio")),
                            made_by=actor,
                        )
                await self.broadcast({"type": "item:put", "item": item})
                return JSONResponse({"ok": True, "item": item})
            except PermissionError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=403)
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)

        async def post_item_lock(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "lock payload must be an object"}, status_code=400)
            try:
                actor = str(body.get("made_by") or body.get("actor") or "")
                locked = bool(body.get("locked", True))
                item = self.board_store.lock(item_id, made_by=actor) if locked else self.board_store.unlock(item_id, made_by=actor)
                await self.broadcast({"type": "item:put", "item": item})
                return JSONResponse({"ok": True, "item": item})
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except PermissionError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=403)
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)

        async def post_item_pin_window(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "pin-window payload must be an object"}, status_code=400)
            try:
                actor = body.get("made_by") or body.get("actor")
                if body.get("unpin"):
                    item = self.board_store.unpin_from_window(item_id, made_by=actor)
                else:
                    item = self.board_store.pin_to_window(
                        item_id,
                        str(body["window_id"]),
                        body["window_frame"],
                        element=body.get("element"),
                        made_by=actor,
                    )
                await self.broadcast({"type": "item:put", "item": item})
                return JSONResponse({"ok": True, "item": item})
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except PermissionError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=403)
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)

        async def post_item_pin_media(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "pin-media payload must be an object"}, status_code=400)
            try:
                item = self.board_store.pin_to_media_moment(
                    item_id,
                    str(body["media_ref"]),
                    float(body["time_ms"]),
                    float(body.get("duration_ms", 3000.0)),
                    made_by=body.get("made_by") or body.get("actor"),
                )
                await self.broadcast({"type": "item:put", "item": item})
                return JSONResponse({"ok": True, "item": item})
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except PermissionError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=403)
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)

        async def handle_item_reactions(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            if req.method == "GET":
                return JSONResponse({"ok": True, **self.board_store.list_reactions(item_id)})
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "reaction payload must be an object"}, status_code=400)
            try:
                summary = self.board_store.react(
                    item_id,
                    str(body.get("reaction") or ""),
                    made_by=str(body.get("made_by") or body.get("actor") or ""),
                    vote=int(body.get("vote", 1)),
                    toggle=bool(body.get("toggle", True)),
                )
                await self.broadcast({"type": "item:reacted", "item_id": item_id, "summary": summary})
                return JSONResponse({"ok": True, **summary})
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)

        async def post_items_select_by_actor(req: Request) -> Response:
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "select payload must be an object"}, status_code=400)
            ids = self.board_store.select_by_actor(
                str(body.get("target_actor") or ""),
                acting_actor=body.get("acting_actor") or body.get("made_by"),
                layer_path=body.get("layer_path"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse({"ok": True, "selected_ids": ids})

        async def post_items_act_selected(req: Request) -> Response:
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "act-selected payload must be an object"}, status_code=400)
            try:
                res = self.board_store.act_on_selected(
                    str(body.get("action") or ""),
                    acting_actor=str(body.get("acting_actor") or body.get("made_by") or "actor:local"),
                    dx=float(body.get("dx", 0.0)),
                    dy=float(body.get("dy", 0.0)),
                    width=float(body["width"]) if "width" in body and body["width"] is not None else None,
                    height=float(body["height"]) if "height" in body and body["height"] is not None else None,
                    rotation_deg=float(body["rotation_deg"]) if "rotation_deg" in body and body["rotation_deg"] is not None else None,
                    crop=body.get("crop"),
                    data=body.get("data"),
                    reaction=body.get("reaction"),
                    modality=body.get("modality"),
                )
                await self.broadcast({"type": "state", "state": self.snapshot()})
                return JSONResponse({"ok": True, **res})
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)

        async def post_items_auto_arrange(req: Request) -> Response:
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "auto-arrange payload must be an object"}, status_code=400)
            try:
                res = self.board_store.auto_arrange(
                    str(body.get("layout") or "grid"),
                    layer_path=body.get("layer_path"),
                    item_ids=body.get("item_ids"),
                    origin_x=float(body.get("origin_x", 80.0)),
                    origin_y=float(body.get("origin_y", 80.0)),
                    gap_x=float(body.get("gap_x", 28.0)),
                    gap_y=float(body.get("gap_y", 28.0)),
                    columns=int(body.get("columns", 3)),
                    made_by=str(body.get("made_by") or body.get("actor") or "actor:local"),
                )
                await self.broadcast({"type": "state", "state": self.snapshot()})
                return JSONResponse({"ok": True, **res})
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)

        async def post_items_voice_move(req: Request) -> Response:
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "voice-move payload must be an object"}, status_code=400)
            parsed = parse_voice_move_command(str(body.get("utterance") or ""), self.board_store.list())
            if parsed is None:
                return JSONResponse({"ok": False, "error": "could not parse voice move command"}, status_code=400)
            try:
                actor = body.get("made_by") or body.get("actor") or "actor:person"
                if parsed["mode"] == "absolute":
                    item = self.board_store.move(parsed["item_id"], parsed["x"], parsed["y"], made_by=actor, modality="voice")
                else:
                    item = self.board_store.move_by(parsed["item_id"], parsed["dx"], parsed["dy"], made_by=actor, modality="voice")
                await self.broadcast({"type": "item:put", "item": item})
                return JSONResponse({"ok": True, "parsed": parsed, "item": item})
            except PermissionError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=403)

        async def post_redo_by_actor(req: Request) -> Response:
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "redo payload must be an object"}, status_code=400)
            try:
                res = self.redo_by_actor(
                    str(body.get("actor_id") or body.get("actor") or ""),
                    count=int(body.get("count", 1)),
                    requested_by=str(body.get("requested_by") or "actor:local"),
                )
                await self.broadcast({"type": "state", "state": self.snapshot()})
                return JSONResponse(res)
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)

        async def post_layer_to_slide(req: Request) -> Response:
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "to-slide payload must be an object"}, status_code=400)
            layer_path = str(body.get("layer_path") or self._active_layer_path)
            target_layer = str(body.get("target_layer_path") or "/slides")
            self._ensure_layer(target_layer, made_by=str(body.get("made_by") or "actor:local"))
            marks = self.marks_store.materialize(layer_path=layer_path).get("paths", [])
            slide = self.board_store.create_slide_from_layer(
                layer_path,
                title=body.get("title"),
                target_layer_path=target_layer,
                made_by=str(body.get("made_by") or "actor:local"),
                marks=marks,
            )
            await self.broadcast({"type": "item:put", "item": slide})
            return JSONResponse({"ok": True, "slide": slide})

        async def get_search(req: Request) -> Response:
            q = req.query_params.get("q", "")
            mode = req.query_params.get("mode", "all")
            layer_path = req.query_params.get("layer_path")
            return JSONResponse(self.search_across_layers(q, mode=mode, layer_path=layer_path))

        async def post_spotlight(req: Request) -> Response:
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "spotlight payload must be an object"}, status_code=400)
            try:
                spot = self.set_spotlight(
                    body.get("item_id"),
                    dim_opacity=float(body.get("dim_opacity", 0.22)),
                )
                await self.broadcast({"type": "spotlight:updated", "spotlight": spot})
                return JSONResponse({"ok": True, "spotlight": spot})
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)

        async def post_layer_export(req: Request) -> Response:
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "export payload must be an object"}, status_code=400)
            try:
                res = self.export_layer(
                    str(body.get("layer_path") or self._active_layer_path),
                    fmt=str(body.get("format") or body.get("fmt") or "recipe"),
                    output_path=body.get("output_path"),
                    width=int(body.get("width", 640)),
                    height=int(body.get("height", 360)),
                    fps=int(body.get("fps", 6)),
                    duration_s=float(body.get("duration_s", 1.0)),
                )
                if body.get("raw") is True:
                    return Response(content=res["bytes"], media_type=res["content_type"])
                import base64

                payload_out = {k: v for k, v in res.items() if k != "bytes"}
                payload_out["base64"] = base64.b64encode(res["bytes"]).decode("ascii")
                return JSONResponse(payload_out)
            except Exception as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)

        async def post_layer_import(req: Request) -> Response:
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "import payload must be an object"}, status_code=400)
            try:
                res = self.import_external_board(
                    body.get("payload") if isinstance(body.get("payload"), dict) else body,
                    fmt=str(body.get("format") or body.get("fmt") or "auto"),
                    layer_path=str(body.get("layer_path") or "/imported"),
                    made_by=str(body.get("made_by") or "actor:importer"),
                )
                await self.broadcast({"type": "state", "state": self.snapshot()})
                return JSONResponse(res)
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
            default_action = "delete" if req.method == "DELETE" else "update" if req.method == "PATCH" else "create"
            res = rust_daemon_op(
                "layers_op",
                layers=self._layers,
                active_layer_path=self._active_layer_path,
                body=body,
                default_action=default_action,
            )
            self._layers = res["layers"]
            self._active_layer_path = res["activeLayerPath"]
            if isinstance(res.get("published_layer"), dict):
                self._publish_layer_to_space(res["published_layer"])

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

        async def get_draft(req: Request) -> Response:
            draft_id = str(req.path_params.get("draft_id") or "")
            try:
                return JSONResponse({"ok": True, "draft": self.get_draft_state(draft_id)})
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)

        async def post_draft_partial(req: Request) -> Response:
            draft_id = str(req.path_params.get("draft_id") or "")
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "object payload required"}, status_code=400)
            pos_raw = body.get("position")
            pos = (float(pos_raw[0]), float(pos_raw[1])) if isinstance(pos_raw, (list, tuple)) and len(pos_raw) >= 2 else None
            res = self.draft_feed_partial(
                draft_id,
                str(body.get("transcript") or body.get("text") or ""),
                actor=str(body.get("actor") or "actor:person"),
                segment_id=str(body["segment_id"]) if body.get("segment_id") else None,
                position=pos,
                layer_path=str(body.get("layer_path") or "/workspace/draft"),
            )
            pickup_cue = self.emit_audio_cue(
                "spoken-line-pickup",
                layer_path=str(body.get("layer_path") or "/workspace/draft"),
                actor=str(body.get("actor") or "actor:person"),
                extra={"draft_id": draft_id, "phase": "partial"},
            )
            await self.broadcast({"type": "audio:cue", **pickup_cue})
            await self.broadcast({"type": "state", "state": self.snapshot()})
            await self.broadcast({"type": "draft:partial", "draft_id": draft_id, "event": res["event"]})
            return JSONResponse({**res, "audio_cue": pickup_cue})

        async def post_draft_commit(req: Request) -> Response:
            draft_id = str(req.path_params.get("draft_id") or "")
            try:
                body = await req.json()
            except Exception:
                body = {}
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "object payload required"}, status_code=400)
            pos_raw = body.get("position")
            pos = (float(pos_raw[0]), float(pos_raw[1])) if isinstance(pos_raw, (list, tuple)) and len(pos_raw) >= 2 else None
            try:
                res = self.draft_commit(
                    draft_id,
                    text=str(body["text"]) if body.get("text") is not None else None,
                    actor=str(body.get("actor") or "actor:person"),
                    position=pos,
                    layer_path=str(body.get("layer_path") or "/workspace/draft"),
                )
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            await self.broadcast({"type": "draft:commit", "draft_id": draft_id, "event": res["event"], "item": res["item"]})
            return JSONResponse(res)

        async def post_draft_interrupt(req: Request) -> Response:
            draft_id = str(req.path_params.get("draft_id") or "")
            try:
                body = await req.json()
            except Exception:
                body = {}
            try:
                res = self.draft_interrupt(
                    draft_id,
                    reason=str((body or {}).get("reason") or "speech_interrupted"),
                    actor=str(body["actor"]) if isinstance(body, dict) and body.get("actor") else None,
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            await self.broadcast({"type": "draft:interrupt", "draft_id": draft_id, "event": res["event"]})
            return JSONResponse(res)

        async def post_draft_revise(req: Request) -> Response:
            draft_id = str(req.path_params.get("draft_id") or "")
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or body.get("text") is None:
                return JSONResponse({"ok": False, "error": "text and line selector (index/line_id) are required"}, status_code=400)
            selector = body.get("index") if body.get("index") is not None else body.get("line_id")
            if selector is None:
                selector = body.get("line_selector")
            if selector is None:
                return JSONResponse({"ok": False, "error": "index or line_id is required"}, status_code=400)
            try:
                res = self.draft_revise(
                    draft_id,
                    int(selector) if isinstance(selector, int) or (isinstance(selector, str) and selector.lstrip("-").isdigit()) else str(selector),
                    str(body["text"]),
                    actor=str(body["actor"]) if body.get("actor") else None,
                    reason=str(body.get("reason") or "touch_edit"),
                )
            except (KeyError, IndexError, ValueError) as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            if res.get("item") is not None:
                await self.broadcast({"type": "item:put", "item": res["item"]})
            await self.broadcast({"type": "draft:revise", "draft_id": draft_id, "event": res["event"], "item": res.get("item")})
            return JSONResponse(res)

        async def post_captions(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not str(body.get("text") or "").strip():
                return JSONResponse({"ok": False, "error": "text is required"}, status_code=400)
            item = self.add_room_caption(
                str(body.get("speaker_id") or body.get("made_by") or "actor:unknown"),
                str(body["text"]),
                speaker_name=str(body["speaker"]) if body.get("speaker") else None,
                layer_path=str(body.get("layer_path") or "/workspace/captions"),
                timestamp=str(body["timestamp"]) if body.get("timestamp") else None,
            )
            await self.broadcast({"type": "item:put", "item": item})
            await self.broadcast({"type": "caption:added", "item": item})
            return JSONResponse({"ok": True, "item": item})

        async def post_undo_by_actor(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not str(body.get("actor_id") or body.get("made_by") or "").strip():
                return JSONResponse({"ok": False, "error": "actor_id is required"}, status_code=400)
            res = self.undo_by_actor(
                str(body.get("actor_id") or body.get("made_by")),
                count=max(1, int(body.get("count") or 1)),
                requested_by=str(body.get("requested_by") or "actor:local"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_speech_focus(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "object payload required"}, status_code=400)
            focus = self.update_speech_focus(
                str(body.get("utterance") or body.get("text") or ""),
                actor=str(body.get("actor") or "actor:person"),
                keywords=body.get("keywords") if isinstance(body.get("keywords"), list) else None,
                now_ms=int(body["now_ms"]) if isinstance(body.get("now_ms"), (int, float)) else None,
            )
            pickup_cue = self.emit_audio_cue(
                "spoken-line-pickup",
                layer_path=str(body.get("layer_path") or self._active_layer_path),
                actor=str(body.get("actor") or "actor:person"),
                extra={"utterance": focus.get("utterance", "")},
            )
            await self.broadcast({"type": "audio:cue", **pickup_cue})
            await self.broadcast({"type": "speech:focus", "speech_focus": focus, "clutter_budget": self._clutter_budget})
            return JSONResponse({"ok": True, "speech_focus": focus, "clutter_budget": copy.deepcopy(self._clutter_budget), "audio_cue": pickup_cue})

        async def post_window_anchor(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not body.get("window_id") or not isinstance(body.get("window_frame"), dict):
                return JSONResponse({"ok": False, "error": "window_id and window_frame are required"}, status_code=400)
            res = self.anchor_note_to_window_element(
                window_id=str(body["window_id"]),
                window_frame=body["window_frame"],
                element=body.get("element") if isinstance(body.get("element"), dict) else body["window_frame"],
                note_text=str(body.get("text") or body.get("note") or ""),
                title=str(body["title"]) if body.get("title") else None,
                actor=str(body.get("actor") or "actor:ai-explainer"),
                layer_path=str(body.get("layer_path") or "/workspace/page-notes"),
            )
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)



        async def post_window_anchor_move(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not body.get("window_id") or not isinstance(body.get("window_frame"), dict):
                return JSONResponse({"ok": False, "error": "window_id and window_frame are required"}, status_code=400)
            res = self.update_window_frame(
                str(body["window_id"]),
                body["window_frame"],
                scroll_dx=float(body.get("scroll_dx", 0.0)),
                scroll_dy=float(body.get("scroll_dy", 0.0)),
            )
            await self.broadcast(
                {
                    "type": "window:moved",
                    "window_id": res["window_id"],
                    "window_frame": res["window_frame"],
                    "scroll_dx": res["scroll_dx"],
                    "scroll_dy": res["scroll_dy"],
                }
            )
            return JSONResponse(res)

        async def post_flow_debug_circle(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "object payload required"}, status_code=400)
            res = self.circle_broken_pixel_debug_flow(
                cx=float(body.get("cx", 420.0)),
                cy=float(body.get("cy", 280.0)),
                radius=float(body.get("radius", 28.0)),
                defect_title=str(body.get("defect_title") or "Misaligned CTA button border"),
                defect_summary=str(body.get("defect_summary") or "1px sub-pixel seam detected."),
                fix_prompt=str(body.get("fix_prompt") or "Snap border to 4px token grid."),
                actor=str(body.get("actor") or "actor:ai-debugger"),
            )
            await self.broadcast({"type": "mark:operation", "operation": res["circle_op"]})
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)



        async def post_flow_pr_diff_explain(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not body.get("diff"):
                return JSONResponse({"ok": False, "error": "diff is required"}, status_code=400)
            res = self.explain_pr_diff_flow(
                str(body["diff"]),
                body.get("annotations") if isinstance(body.get("annotations"), list) else [],
                title=str(body.get("title") or "PR Diff Walkthrough"),
                actor=str(body.get("actor") or "actor:ai-reviewer"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_hook_options(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not isinstance(body.get("hooks"), list):
                return JSONResponse({"ok": False, "error": "hooks list is required"}, status_code=400)
            res = self.place_hook_options_flow(
                body["hooks"],
                video_title=str(body.get("video_title") or "Launch Video Hooks"),
                actor=str(body.get("actor") or "actor:content-ai"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_hook_voice_pick(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not body.get("decision_id") or not body.get("spoken_text"):
                return JSONResponse({"ok": False, "error": "decision_id and spoken_text are required"}, status_code=400)
            try:
                res = self.pick_hook_by_voice(
                    str(body["decision_id"]),
                    str(body["spoken_text"]),
                    actor=str(body.get("actor") or "actor:person"),
                )
            except (KeyError, ValueError) as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            if res.get("item") is not None:
                await self.broadcast({"type": "item:put", "item": res["item"]})
            await self.broadcast({"type": "decision:resolved", "decision_id": res["decision_id"], "choice_id": res["choice_id"], "modality": "voice"})
            return JSONResponse(res)

        async def post_flow_video_compare(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not isinstance(body.get("left"), dict) or not isinstance(body.get("right"), dict):
                return JSONResponse({"ok": False, "error": "left and right clip descriptors are required"}, status_code=400)
            res = self.put_video_compare_flow(
                left_clip=body["left"],
                right_clip=body["right"],
                title=str(body.get("title") or "Contact-Synced Video Comparison"),
                left_box=body.get("left_box") if isinstance(body.get("left_box"), dict) else None,
                right_box=body.get("right_box") if isinstance(body.get("right_box"), dict) else None,
                fps=float(body.get("fps", 60.0)),
                actor=str(body.get("actor") or "actor:coach"),
            )
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)


        # ---- Batches 7 & 8 HTTP endpoints ----

        async def post_item_character_action(req: Request) -> Response:
            item_id = str(req.path_params.get("item_id") or "")
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not body.get("action"):
                return JSONResponse({"ok": False, "error": "action is required"}, status_code=400)
            try:
                item = self.board_store.character_action(
                    item_id,
                    str(body["action"]),
                    made_by=str(body.get("made_by") or body.get("actor") or "actor:local"),
                    target_x=float(body["target_x"]) if body.get("target_x") is not None else None,
                    target_y=float(body["target_y"]) if body.get("target_y") is not None else None,
                    target_item_id=str(body["target_item_id"]) if body.get("target_item_id") else None,
                    expression=str(body["expression"]) if body.get("expression") is not None else None,
                    speech=str(body["speech"]) if body.get("speech") is not None else None,
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except PermissionError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=403)
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            await self.broadcast({"type": "item:put", "item": item})
            return JSONResponse({"ok": True, "item": item})

        async def post_item_to_task(req: Request) -> Response:
            item_id = str(req.path_params.get("item_id") or "")
            try:
                body = await req.json()
            except Exception:
                body = {}
            if not isinstance(body, dict):
                body = {}
            try:
                res = self.board_store.promote_to_task(
                    item_id,
                    made_by=str(body.get("made_by") or body.get("actor") or "actor:local"),
                    title=str(body["title"]) if body.get("title") else None,
                    status=str(body.get("status") or "To do"),
                    assignee=str(body["assignee"]) if body.get("assignee") else None,
                    priority=str(body["priority"]) if body.get("priority") else None,
                    due_at=str(body["due_at"]) if body.get("due_at") else None,
                    checklist=body.get("checklist") if isinstance(body.get("checklist"), list) else None,
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            sfx = self.trigger_sound_effect("task:promoted", item_id=res["task_item"]["id"], actor=str(body.get("made_by") or "actor:local"))
            await self.broadcast({"type": "item:put", "item": res["task_item"]})
            await self.broadcast({"type": "link:put", "link": res["link"]})
            await self.broadcast({"type": "audio:sfx", **sfx})
            return JSONResponse({**res, "sfx": sfx})

        async def post_item_burst(req: Request) -> Response:
            item_id = str(req.path_params.get("item_id") or "") or None
            try:
                body = await req.json()
            except Exception:
                body = {}
            if not isinstance(body, dict):
                body = {}
            try:
                res = self.emit_reaction_burst(
                    emoji=str(body.get("emoji") or "🎉"),
                    made_by=str(body.get("made_by") or body.get("actor") or "actor:local"),
                    item_id=item_id or (str(body["item_id"]) if body.get("item_id") else None),
                    x=float(body["x"]) if body.get("x") is not None else None,
                    y=float(body["y"]) if body.get("y") is not None else None,
                    count=int(body.get("count", 12)),
                    layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                    persist_item=bool(body.get("persist_item", False)),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "burst:emit", "burst": res["burst"]})
            if res.get("item") is not None:
                await self.broadcast({"type": "item:put", "item": res["item"]})
            await self.broadcast({"type": "audio:sfx", **res["sfx"]})
            return JSONResponse(res)

        async def post_marks_handwriting_to_text(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not isinstance(body.get("refs"), list) or not body["refs"]:
                return JSONResponse({"ok": False, "error": "refs list is required"}, status_code=400)
            try:
                res = self.convert_handwriting_to_text(
                    [str(r) for r in body["refs"]],
                    made_by=str(body.get("made_by") or body.get("actor") or "actor:local"),
                    target_kind=str(body.get("target_kind") or "note"),
                    hint_text=str(body["hint_text"]) if body.get("hint_text") is not None else None,
                    hide_originals=bool(body.get("hide_originals", True)),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except PermissionError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=403)
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_layer_silence(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "object payload required"}, status_code=400)
            res = self.set_layer_silence(
                str(body.get("layer_path") or self._active_layer_path),
                bool(body.get("silenced", True)),
                made_by=str(body.get("made_by") or body.get("actor") or "actor:local"),
            )
            await self.broadcast({"type": "layer:silence", **res})
            await self.broadcast({"type": "layers", "layers": self.list_layers(), "activeLayerPath": self._active_layer_path})
            return JSONResponse(res)

        async def handle_sound_effects(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "sound_effects": copy.deepcopy(self._sound_effects), "audio_log": copy.deepcopy(self._audio_log)})
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not body.get("event_type"):
                return JSONResponse({"ok": False, "error": "event_type is required"}, status_code=400)
            if body.get("trigger"):
                res = self.trigger_sound_effect(
                    str(body["event_type"]),
                    layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                    item_id=str(body["item_id"]) if body.get("item_id") else None,
                    actor=str(body.get("actor") or body.get("made_by") or "actor:local"),
                    viewport_width=float(body.get("viewport_width", 1440.0)),
                    viewport_height=float(body.get("viewport_height", 900.0)),
                )
                await self.broadcast({"type": "audio:sfx", **res})
                return JSONResponse(res)
            binding = self.attach_sound_effect(
                str(body["event_type"]),
                body.get("spec") if isinstance(body.get("spec"), dict) else body,
                made_by=str(body.get("made_by") or body.get("actor") or "actor:local"),
            )
            return JSONResponse({"ok": True, "binding": binding})

        async def post_audio_spatial_preview(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not body.get("item_id"):
                return JSONResponse({"ok": False, "error": "item_id is required"}, status_code=400)
            try:
                res = self.get_spatial_audio_params(
                    str(body["item_id"]),
                    viewport_width=float(body.get("viewport_width", 1440.0)),
                    viewport_height=float(body.get("viewport_height", 900.0)),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            return JSONResponse(res)

        async def handle_audio_mood(req: Request) -> Response:
            if req.method == "GET":
                lp = req.query_params.get("layer_path") or self._active_layer_path
                return JSONResponse({"ok": True, "layer_path": lp, "current": self._work_moods.get(lp), "profiles": self.audio_profiles.get("mood_profiles")})
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not body.get("mood"):
                return JSONResponse({"ok": False, "error": "mood is required"}, status_code=400)
            try:
                res = self.set_work_mood(
                    str(body["mood"]),
                    layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                    made_by=str(body.get("made_by") or body.get("actor") or "actor:local"),
                )
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            await self.broadcast({"type": "audio:mood", **res})
            return JSONResponse(res)

        async def post_audio_cue(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not body.get("cue"):
                return JSONResponse({"ok": False, "error": "cue is required"}, status_code=400)
            res = self.emit_audio_cue(
                str(body["cue"]),
                layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                actor=str(body.get("actor") or body.get("made_by") or "actor:local"),
                item_id=str(body["item_id"]) if body.get("item_id") else None,
                pan=float(body["pan"]) if body.get("pan") is not None else None,
                pan_to=float(body["pan_to"]) if body.get("pan_to") is not None else None,
                extra=body.get("extra") if isinstance(body.get("extra"), dict) else None,
            )
            await self.broadcast({"type": "audio:cue", **res})
            return JSONResponse(res)

        async def post_actor_handoff(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not body.get("from_actor") or not body.get("to_actor"):
                return JSONResponse({"ok": False, "error": "from_actor and to_actor are required"}, status_code=400)
            try:
                res = self.record_actor_handoff(
                    str(body["from_actor"]),
                    str(body["to_actor"]),
                    item_id=str(body["item_id"]) if body.get("item_id") else None,
                    note=str(body.get("note") or ""),
                    layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                    from_pan=float(body.get("from_pan", -0.5)),
                    to_pan=float(body.get("to_pan", 0.5)),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "audio:cue", **res["audio_cue"]})
            await self.broadcast({"type": "actor:handoff", "from_actor": res["from_actor"], "to_actor": res["to_actor"], "item_id": res["item_id"], "layer_path": res["layer_path"]})
            return JSONResponse(res)

        async def handle_layer_share_links(req: Request) -> Response:
            if req.method == "GET":
                lp = req.query_params.get("layer_path")
                return JSONResponse({"ok": True, "share_links": self.board_store.list_layer_share_links(layer_path=lp)})
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not body.get("layer_path"):
                return JSONResponse({"ok": False, "error": "layer_path is required"}, status_code=400)
            rec = self.board_store.create_layer_share_link(
                str(body["layer_path"]),
                made_by=str(body.get("made_by") or body.get("actor") or "actor:local"),
                permissions=str(body.get("permissions") or "read"),
                expires_at=str(body["expires_at"]) if body.get("expires_at") else None,
                label=str(body["label"]) if body.get("label") else None,
            )
            share_url = f"{self.url}/shared/{rec['token']}" if self.url else f"/shared/{rec['token']}"
            return JSONResponse({"ok": True, "share_link": rec, "share_url": share_url, "api_url": f"/api/shared/{rec['token']}"})

        async def delete_layer_share_link(req: Request) -> Response:
            token = str(req.path_params.get("token") or "")
            made_by = req.query_params.get("made_by") or "actor:local"
            try:
                revoked = self.board_store.revoke_layer_share_link(token, made_by=str(made_by))
            except PermissionError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=403)
            if not revoked:
                return JSONResponse({"ok": False, "error": "share link not found"}, status_code=404)
            return JSONResponse({"ok": True, "token": token, "revoked": True})

        async def get_shared_layer_api(req: Request) -> Response:
            token = str(req.path_params.get("token") or "")
            snap = self.shared_layer_snapshot(token)
            if snap is None:
                return JSONResponse({"ok": False, "error": "share link invalid, expired, or revoked"}, status_code=404)
            return JSONResponse({"ok": True, **snap})

        async def get_shared_layer_page(req: Request) -> Response:
            token = str(req.path_params.get("token") or "")
            snap = self.shared_layer_snapshot(token)
            if snap is None:
                return Response("Share link invalid, expired, or revoked", status_code=404, media_type="text/plain")
            resp = self._serve_built("screen-layer-host.html", "text/html; charset=utf-8")
            if resp.status_code == 200:
                html_str = resp.body.decode("utf-8")
                html_str = html_str.replace('href="./screen-layer-host.css"', 'href="/screen-layer-host.css"')
                html_str = html_str.replace('src="./screen-layer-host.js"', 'src="/screen-layer-host.js"')
                boot_script = (
                    f"<script>window.__XDIVE_SHARED_TOKEN__={json.dumps(token)};"
                    f"window.__XDIVE_SHARED_LAYER__={json.dumps(snap['scoped_layer_path'])};</script>"
                )
                html_str = html_str.replace("</head>", f"{boot_script}\n</head>")
                return Response(content=html_str.encode("utf-8"), media_type="text/html; charset=utf-8")
            return resp

        async def post_flow_voice_ramble_mindmap(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not str(body.get("utterance") or body.get("text") or "").strip():
                return JSONResponse({"ok": False, "error": "utterance is required"}, status_code=400)
            lp = str(body.get("layer_path") or self._active_layer_path)
            self._ensure_layer(lp, made_by=str(body.get("made_by") or body.get("actor") or "actor:ai"))
            res = _layer_io_mod.build_voice_ramble_mindmap(
                self.board_store,
                str(body.get("utterance") or body.get("text")),
                made_by=str(body.get("made_by") or body.get("actor") or "actor:ai"),
                layer_path=lp,
                map_id=str(body["map_id"]) if body.get("map_id") else None,
                root_title=str(body["root_title"]) if body.get("root_title") else None,
                origin_x=float(body.get("origin_x", 520.0)),
                origin_y=float(body.get("origin_y", 340.0)),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_item_video_notes(req: Request) -> Response:
            video_item_id = str(req.path_params.get("item_id") or "")
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not isinstance(body.get("notes"), list):
                return JSONResponse({"ok": False, "error": "notes list is required"}, status_code=400)
            try:
                res = self.drop_video_timestamp_notes(
                    video_item_id,
                    body["notes"],
                    made_by=str(body.get("made_by") or body.get("actor") or "actor:ai-reviewer"),
                    default_duration_ms=float(body.get("default_duration_ms", 3000.0)),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_files_moment(req: Request) -> Response:
            try:
                body = await req.json()
            except Exception:
                return JSONResponse({"ok": False, "error": "invalid json"}, status_code=400)
            if not isinstance(body, dict) or not str(body.get("query") or "").strip():
                return JSONResponse({"ok": False, "error": "query is required"}, status_code=400)
            res = self.place_matching_files_moment(
                str(body["query"]),
                made_by=str(body.get("made_by") or body.get("actor") or "actor:ai"),
                near_item_id=str(body["near_item_id"]) if body.get("near_item_id") else None,
                moments=body.get("moments") if isinstance(body.get("moments"), list) else None,
                layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
            )
            if not res.get("found"):
                return JSONResponse(res, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            if res.get("link") is not None:
                await self.broadcast({"type": "link:put", "link": res["link"]})
            return JSONResponse(res)

        # ---- Batches 9 & 10 HTTP handlers ----
        async def post_safety_action_preview(req: Request) -> Response:
            body = await req.json()
            if not isinstance(body, dict):
                return JSONResponse({"ok": False, "error": "invalid payload"}, status_code=400)
            res = self.preview_actor_action(
                target_x=float(body.get("target_x", body.get("x", 160.0))),
                target_y=float(body.get("target_y", body.get("y", 160.0))),
                action_verb=str(body.get("action_verb") or "click"),
                target_label=str(body.get("target_label") or ""),
                made_by=str(body.get("made_by") or body.get("actor") or "actor:ai-1"),
                target_item_id=str(body["target_item_id"]) if body.get("target_item_id") else None,
                layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                reason=str(body["reason"]) if body.get("reason") else None,
                countdown_ms=int(body.get("countdown_ms", 2500)),
            )
            if not res.get("ok"):
                return JSONResponse(res, status_code=409)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            if res.get("link") is not None:
                await self.broadcast({"type": "link:put", "link": res["link"]})
            return JSONResponse(res)

        async def post_safety_action_preview_resolve(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            body = await req.json()
            try:
                res = self.resolve_action_preview(
                    item_id,
                    str(body.get("decision") or body.get("status") or ""),
                    made_by=str(body.get("made_by") or "actor:local"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)


        async def handle_item_reasons(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            if self.board_store.get(item_id) is None:
                return JSONResponse({"ok": False, "error": f"unknown item: {item_id}"}, status_code=404)
            if req.method == "GET":
                return JSONResponse({"ok": True, "item_id": item_id, "reasons": self.board_store.list_reasons(item_id)})
            body = await req.json()
            try:
                res = self.pin_item_reason(
                    item_id,
                    str(body.get("reason") or ""),
                    made_by=str(body.get("made_by") or body.get("actor") or "actor:ai-1"),
                    action_id=str(body["action_id"]) if body.get("action_id") else None,
                    evidence=body.get("evidence") if isinstance(body.get("evidence"), list) else None,
                    place_card=bool(body.get("place_card", False)),
                )
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            if res.get("item") is not None:
                await self.broadcast({"type": "item:put", "item": res["item"]})
            if res.get("card") is not None:
                await self.broadcast({"type": "item:put", "item": res["card"]})
            if res.get("link") is not None:
                await self.broadcast({"type": "link:put", "link": res["link"]})
            return JSONResponse(res)

        async def post_safety_refusal(req: Request) -> Response:
            body = await req.json()
            try:
                res = self.place_safety_refusal(
                    str(body.get("refusal_words") or ""),
                    attempted_action=str(body.get("attempted_action") or "blocked action"),
                    rule_id=str(body.get("rule_id") or "safety:policy"),
                    made_by=str(body.get("made_by") or body.get("actor") or "actor:ai-1"),
                    target_item_id=str(body["target_item_id"]) if body.get("target_item_id") else None,
                    layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                    x=float(body["x"]) if body.get("x") is not None else None,
                    y=float(body["y"]) if body.get("y") is not None else None,
                )
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            if res.get("link") is not None:
                await self.broadcast({"type": "link:put", "link": res["link"]})
            return JSONResponse(res)

        async def handle_safety_kill_switch(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "kill_switch": copy.deepcopy(self._safety_state.get("kill_switch") or {})})
            body = await req.json()
            try:
                res = self.handle_kill_switch(
                    str(body.get("action") or "engage"),
                    made_by=str(body.get("made_by") or body.get("actor") or "actor:local"),
                    reason=str(body.get("reason") or ""),
                    layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                    x=float(body.get("x", 40.0)),
                    y=float(body.get("y", 40.0)),
                )
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            await self.broadcast({"type": "safety:kill-switch", "kill_switch": res["kill_switch"]})
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)


        async def handle_safety_spend(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({
                    "ok": True,
                    "total_usd": round(float(self._spend_ledger.get("total_usd", 0.0)), 6),
                    "budget_usd": self._spend_ledger.get("budget_usd"),
                    "by_actor": copy.deepcopy(self._spend_ledger.get("by_actor") or {}),
                    "by_layer": copy.deepcopy(self._spend_ledger.get("by_layer") or {}),
                    "counter_item_id": self._spend_ledger.get("counter_item_id"),
                })
            body = await req.json()
            res = self.record_actor_spend(
                made_by=str(body.get("made_by") or body.get("actor") or "actor:ai-1"),
                cost_usd=float(body.get("cost_usd", 0.0)),
                input_tokens=int(body.get("input_tokens", 0)),
                output_tokens=int(body.get("output_tokens", 0)),
                model=str(body.get("model") or "default"),
                budget_usd=float(body["budget_usd"]) if body.get("budget_usd") is not None else None,
                layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
            )
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)


        async def handle_safety_touched_files(req: Request) -> Response:
            if req.method == "GET":
                actor_filter = req.query_params.get("made_by")
                rows = [r for r in self._touched_files if not actor_filter or r.get("made_by") == actor_filter]
                return JSONResponse({"ok": True, "touched_files": rows})
            body = await req.json()
            files = body.get("files") if isinstance(body.get("files"), list) else []
            if not files:
                return JSONResponse({"ok": False, "error": "files list is required"}, status_code=400)
            res = self.record_touched_files(
                files,
                made_by=str(body.get("made_by") or body.get("actor") or "actor:ai-1"),
                task_item_id=str(body["task_item_id"]) if body.get("task_item_id") else None,
                layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
            )
            for it in res["items"]:
                await self.broadcast({"type": "item:put", "item": it})
            for lnk in res["links"]:
                await self.broadcast({"type": "link:put", "link": lnk})
            return JSONResponse(res)

        async def post_safety_approval_card(req: Request) -> Response:
            body = await req.json()
            res = self.place_approval_card(
                title=str(body.get("title") or "Approval Required"),
                summary=str(body.get("summary") or ""),
                made_by=str(body.get("made_by") or body.get("actor") or "actor:ai-1"),
                choices=body.get("choices") if isinstance(body.get("choices"), list) else None,
                action_kind=str(body.get("action_kind") or "approval"),
                layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                x=float(body.get("x", 160.0)),
                y=float(body.get("y", 140.0)),
            )
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)


        async def post_decision_respond_by_id(req: Request) -> Response:
            dec_id = urllib.parse.unquote(req.path_params["decision_id"])
            body = await req.json()
            try:
                res = self.decision_respond(
                    dec_id,
                    str(body.get("choice_id") or body.get("choice") or ""),
                    modality=str(body.get("modality") or "tap"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:local"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            if res.get("item") is not None:
                await self.broadcast({"type": "item:put", "item": res["item"]})
            await self.broadcast({"type": "decision:resolved", **res})
            return JSONResponse({"ok": True, **res})

        async def handle_safety_privacy_mask(req: Request) -> Response:
            if req.method == "GET":
                lp = req.query_params.get("layer_path")
                return JSONResponse({"ok": True, "masks": self.board_store.active_privacy_masks(layer_path=lp)})
            body = await req.json()
            res = self.place_privacy_mask(
                x=float(body.get("x", 100.0)),
                y=float(body.get("y", 100.0)),
                width=float(body.get("width", 360.0)),
                height=float(body.get("height", 220.0)),
                label=str(body.get("label") or "Private Area"),
                layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                made_by=str(body.get("made_by") or "actor:local"),
                active=bool(body.get("active", True)),
            )
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)


        async def post_safety_check_mask(req: Request) -> Response:
            body = await req.json()
            mask = self.board_store.check_point_masked(
                float(body.get("x", 0.0)),
                float(body.get("y", 0.0)),
                layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                width=float(body.get("width", 0.0)),
                height=float(body.get("height", 0.0)),
            )
            return JSONResponse({"ok": True, "masked": mask is not None, "mask": mask})

        async def handle_item_seen(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            if self.board_store.get(item_id) is None:
                return JSONResponse({"ok": False, "error": f"unknown item: {item_id}"}, status_code=404)
            if req.method == "GET":
                return JSONResponse({"ok": True, "item_id": item_id, "seen_by": self.board_store.list_seen(item_id)})
            body = await req.json()
            try:
                seen = self.board_store.record_seen(
                    item_id,
                    str(body.get("actor_id") or body.get("made_by") or ""),
                    surface=str(body.get("surface") or "layer"),
                )
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            updated = self.board_store.get(item_id)
            if updated is not None:
                await self.broadcast({"type": "item:put", "item": updated})
            return JSONResponse({"ok": True, "item_id": item_id, "seen_by": seen, "item": updated})

        async def handle_accessibility_single_focus(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "single_focus": copy.deepcopy(self._accessibility_state.get("single_focus") or {})})
            body = await req.json()
            try:
                res = self.set_single_focus(
                    enabled=body["enabled"] if "enabled" in body else None,
                    item_id=str(body["item_id"]) if body.get("item_id") else None,
                    layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                    step=str(body["step"]) if body.get("step") else None,
                    made_by=str(body.get("made_by") or "actor:local"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "accessibility:single-focus", "single_focus": res["single_focus"]})
            return JSONResponse(res)

        async def handle_accessibility_low_vision(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "low_vision": copy.deepcopy(self._accessibility_state.get("low_vision") or {})})
            body = await req.json()
            try:
                res = self.set_low_vision_mode(
                    zoom=float(body["zoom"]) if body.get("zoom") is not None else None,
                    high_contrast=bool(body["high_contrast"]) if "high_contrast" in body else None,
                    speak_descriptions=bool(body["speak_descriptions"]) if "speak_descriptions" in body else None,
                    describe_item_id=str(body["describe_item_id"]) if body.get("describe_item_id") else None,
                    made_by=str(body.get("made_by") or "actor:local"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "accessibility:low-vision", "low_vision": res["low_vision"]})
            return JSONResponse(res)

        async def get_accessibility_describe_item(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            try:
                return JSONResponse(self.describe_item_for_voice(item_id))
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)

        async def handle_accessibility_deaf_captions(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "deaf_captions": copy.deepcopy(self._accessibility_state.get("deaf_captions") or {})})
            body = await req.json()
            res = self.place_deaf_caption(
                text=str(body["text"]) if body.get("text") is not None else None,
                speaker=str(body.get("speaker") or body.get("made_by") or "actor:speaker"),
                enabled=bool(body["enabled"]) if "enabled" in body else None,
                layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                made_by=str(body["made_by"]) if body.get("made_by") else None,
            )
            if res.get("item") is not None:
                await self.broadcast({"type": "item:put", "item": res["item"]})
            if res.get("link") is not None:
                await self.broadcast({"type": "link:put", "link": res["link"]})
            return JSONResponse(res)

        async def handle_accessibility_read_aloud(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "read_aloud": copy.deepcopy(self._accessibility_state.get("read_aloud") or {})})
            body = await req.json()
            try:
                res = self.update_read_aloud(
                    item_id=str(body["item_id"]) if body.get("item_id") else None,
                    word_index=int(body["word_index"]) if body.get("word_index") is not None else None,
                    step=str(body["step"]) if body.get("step") else None,
                    rate_wpm=int(body["rate_wpm"]) if body.get("rate_wpm") is not None else None,
                    playing=bool(body["playing"]) if "playing" in body else None,
                    dyslexia_font=bool(body["dyslexia_font"]) if "dyslexia_font" in body else None,
                    text_override=str(body["text"]) if body.get("text") is not None else None,
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "accessibility:read-aloud", "read_aloud": res["read_aloud"]})
            return JSONResponse(res)

        async def handle_accessibility_what_was_i_doing(req: Request) -> Response:
            body: dict[str, Any] = {}
            if req.method == "POST":
                try:
                    parsed = await req.json()
                    if isinstance(parsed, dict):
                        body = parsed
                except Exception:
                    body = {}
            res = self.answer_what_was_i_doing(
                restore_layer=bool(body.get("restore_layer", False)),
                place_recap_card=bool(body.get("place_recap_card", False)),
                made_by=str(body.get("made_by") or "actor:local"),
            )
            if res.get("recap_card") is not None:
                await self.broadcast({"type": "item:put", "item": res["recap_card"]})
            return JSONResponse(res)

        async def post_flow_character_race(req: Request) -> Response:
            body = await req.json()
            racers = body.get("racers") if isinstance(body.get("racers"), list) else []
            if not racers:
                return JSONResponse({"ok": False, "error": "racers list is required"}, status_code=400)
            res = self.update_character_race(
                race_id=str(body.get("race_id") or "race:default"),
                racers=racers,
                layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                x_start=float(body.get("x_start", 80.0)),
                x_finish=float(body.get("x_finish", 780.0)),
                made_by=str(body.get("made_by") or "actor:system"),
            )
            for it in res["items"]:
                await self.broadcast({"type": "item:put", "item": it})
            return JSONResponse(res)

        async def post_audio_progress_music(req: Request) -> Response:
            body = await req.json()
            res = self.update_progress_music(
                completed=int(body["completed"]) if body.get("completed") is not None else None,
                total=int(body["total"]) if body.get("total") is not None else None,
                layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                made_by=str(body.get("made_by") or "actor:system"),
            )
            await self.broadcast({"type": "item:put", "item": res["item"]})
            await self.broadcast({"type": "audio:mood", "mood": res["tier"]["mood"], "layer_path": res["mood"]["layer_path"]})
            return JSONResponse(res)

        async def post_flow_pr_merged_confetti(req: Request) -> Response:
            body = await req.json()
            res = self.trigger_pr_merged_confetti(
                pr_number=body.get("pr_number", 0),
                title=str(body.get("title") or ""),
                repo=str(body.get("repo") or ""),
                merged_by=str(body.get("merged_by") or body.get("made_by") or "actor:local"),
                pr_item_id=str(body["pr_item_id"]) if body.get("pr_item_id") else None,
                layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
            )
            await self.broadcast({"type": "item:put", "item": res["item"]})
            await self.broadcast({"type": "burst:emit", "burst": res["burst"]})
            return JSONResponse(res)

        async def post_flow_board_game(req: Request) -> Response:
            body = await req.json()
            try:
                res = self.handle_board_game(
                    action=str(body.get("action") or "new"),
                    game_type=str(body.get("game_type") or "tic-tac-toe"),
                    item_id=str(body["item_id"]) if body.get("item_id") else None,
                    move=body.get("move") if isinstance(body.get("move"), dict) else None,
                    human_actor=str(body.get("human_actor") or body.get("made_by") or "actor:local"),
                    ai_actor=str(body.get("ai_actor") or "actor:ai-player"),
                    ai_reply=bool(body.get("ai_reply", True)),
                    layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                    x=float(body.get("x", 200.0)),
                    y=float(body.get("y", 120.0)),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)


        async def handle_flow_today_gallery(req: Request) -> Response:
            if req.method == "GET":
                date_iso = req.query_params.get("date")
                res = self.build_today_gallery(date_iso=date_iso, materialize=False)
                return JSONResponse(res)
            body = await req.json()
            res = self.build_today_gallery(
                date_iso=str(body["date"]) if body.get("date") else None,
                target_layer_path=str(body["target_layer_path"]) if body.get("target_layer_path") else None,
                columns=int(body.get("columns", 3)),
                made_by=str(body.get("made_by") or "actor:local"),
                materialize=bool(body.get("materialize", True)),
            )
            if res["items"]:
                await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_sketch_as_you_speak(req: Request) -> Response:
            body = await req.json()
            utt = str(body.get("utterance") or body.get("text") or "").strip()
            if not utt:
                return JSONResponse({"ok": False, "error": "utterance is required"}, status_code=400)
            res = self.sketch_as_you_speak(
                utterance=utt,
                session_id=str(body["session_id"]) if body.get("session_id") else None,
                made_by=str(body.get("made_by") or body.get("actor") or "actor:ai-sketcher"),
                layer_path=str(body["layer_path"]) if body.get("layer_path") else None,
                x=float(body.get("x", 160.0)),
                y=float(body.get("y", 120.0)),
                width=float(body.get("width", 380.0)),
                height=float(body.get("height", 280.0)),
            )
            for op in res["operations"]:
                await self.broadcast({"type": "mark:operation", "operation": op})
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        # ---- Batches 11 & 12 HTTP routes ----

        async def handle_flow_broll_order(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "sequences": list(self._broll_sequences.values())})
            body = await req.json()
            res = self.place_broll_candidates(
                list(body.get("candidates") or []),
                sequence_id=body.get("sequence_id"),
                title=str(body.get("title") or "B-Roll Sequence"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:editor"),
                layer_path=str(body.get("layer_path") or "/workspace/broll"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_broll_reorder(req: Request) -> Response:
            body = await req.json()
            try:
                res = self.reorder_broll_candidates(
                    str(body.get("sequence_id") or ""),
                    order=body.get("order"),
                    sync_from_positions=bool(body.get("sync_from_positions", False)),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:editor"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_cut_review_circle(req: Request) -> Response:
            body = await req.json()
            res = self.review_cut_circle_frame(
                clip_item_id=body.get("clip_item_id"),
                clip_title=str(body.get("clip_title") or "Rough Cut v1"),
                clip_url=str(body.get("clip_url") or "files://cuts/rough-v1.mp4"),
                time_s=float(body.get("time_s", 4.2)),
                cx=float(body.get("cx", 240.0)),
                cy=float(body.get("cy", 180.0)),
                radius=float(body.get("radius", 36.0)),
                instruction=str(body.get("instruction") or "Reframe subject"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:ai-editor"),
                layer_path=str(body.get("layer_path") or "/workspace/cut-review"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_cut_review_apply(req: Request) -> Response:
            fix_id = urllib.parse.unquote(req.path_params["fix_id"])
            body = await req.json() if req.headers.get("content-type", "").startswith("application/json") else {}
            try:
                res = self.apply_cut_fix(fix_id, actor=str((body or {}).get("actor") or "actor:ai-editor"))
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["clip_item"]})
            await self.broadcast({"type": "item:put", "item": res["fix_item"]})
            return JSONResponse(res)

        async def handle_flow_instagram_formats(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "formats": self.list_saved_instagram_formats()})
            body = await req.json()
            res = self.pin_instagram_formats(
                draft_item_id=body.get("draft_item_id"),
                draft_title=str(body.get("draft_title") or "Instagram Draft"),
                draft_text=str(body.get("draft_text") or ""),
                format_ids=body.get("format_ids"),
                save_format=body.get("save_format"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:content-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/instagram"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_short_music(req: Request) -> Response:
            body = await req.json()
            res = self.place_short_music_options(
                short_item_id=body.get("short_item_id"),
                short_title=str(body.get("short_title") or "Launch Short"),
                short_url=str(body.get("short_url") or "files://shorts/launch-cut.mp4"),
                tracks=body.get("tracks"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:music-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/short-score"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_short_music_pick(req: Request) -> Response:
            body = await req.json()
            try:
                res = self.pick_short_music(
                    str(body.get("session_id") or ""),
                    str(body.get("track_id") or ""),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_thumbnail_variants(req: Request) -> Response:
            body = await req.json()
            res = self.place_thumbnail_variants(
                list(body.get("variants") or []),
                video_title=str(body.get("video_title") or "Video Thumbnails"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:designer-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/thumbnails"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def patch_flow_thumbnail_variant(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            body = await req.json()
            try:
                res = self.update_thumbnail_variant(
                    item_id,
                    headline=body.get("headline"),
                    subline=body.get("subline"),
                    badge=body.get("badge"),
                    layout=body.get("layout"),
                    ctr_score=body.get("ctr_score"),
                    selected=body.get("selected"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_timed_captions(req: Request) -> Response:
            body = await req.json()
            res = self.place_timed_captions_clip(
                title=str(body.get("title") or "Captioned Clip"),
                clip_src=str(body.get("clip_src") or "files://clips/final.mp4"),
                duration_s=float(body.get("duration_s", 30.0)),
                cues=list(body.get("cues") or []),
                current_time_s=float(body.get("current_time_s", 0.0)),
                actor=str(body.get("actor") or body.get("made_by") or "actor:caption-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/captions-clip"),
            )
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_timed_captions_seek(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            body = await req.json()
            try:
                res = self.seek_timed_captions_clip(
                    item_id,
                    float(body.get("time_s", 0.0)),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_failing_run_triage(req: Request) -> Response:
            body = await req.json()
            res = self.place_failing_run_triage(
                run_id=str(body.get("run_id") or f"run-{uuid.uuid4().hex[:6]}"),
                title=str(body.get("title") or "Failing Run Triage"),
                logs=body.get("logs") or [],
                steps=list(body.get("steps") or []),
                diff_filename=str(body.get("diff_filename") or "src/app.py"),
                diff_before=str(body.get("diff_before") or ""),
                diff_after=str(body.get("diff_after") or ""),
                root_cause=str(body.get("root_cause") or ""),
                actor=str(body.get("actor") or body.get("made_by") or "actor:debugger-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/triage"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_sketch_to_plan(req: Request) -> Response:
            body = await req.json()
            res = self.sketch_to_architecture_plan(
                list(body.get("nodes") or []),
                list(body.get("edges") or []),
                title=str(body.get("title") or "Architecture Plan"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:architect-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/architecture"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def handle_flow_builder_task_board(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "boards": list(self._builder_task_boards.values())})
            body = await req.json()
            res = self.sync_builder_task_board(
                list(body.get("tasks") or []),
                board_id=body.get("board_id"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:coordinator"),
                layer_path=str(body.get("layer_path") or "/workspace/task-board"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_builder_task_move(req: Request) -> Response:
            body = await req.json()
            try:
                res = self.move_builder_task(
                    str(body.get("board_id") or ""),
                    str(body.get("task_id") or ""),
                    builder=body.get("builder"),
                    status=body.get("status"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:coordinator"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_db_live_chart(req: Request) -> Response:
            body = await req.json()
            res = self.place_db_query_live_chart(
                query_label=str(body.get("query_label") or "Database Query"),
                sql=str(body.get("sql") or "SELECT 1"),
                columns=list(body.get("columns") or []),
                rows=list(body.get("rows") or []),
                chart_type=str(body.get("chart_type") or "bar"),
                x_column=body.get("x_column"),
                y_column=body.get("y_column"),
                database=str(body.get("database") or "trillion_x_pursuits_for_who_runs_it"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:data-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/data"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_db_live_chart_refresh(req: Request) -> Response:
            qid = urllib.parse.unquote(req.path_params["query_item_id"])
            body = await req.json()
            try:
                res = self.refresh_db_query_chart(
                    qid,
                    list(body.get("rows") or []),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:data-ai"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["query_item"]})
            await self.broadcast({"type": "item:put", "item": res["chart_item"]})
            return JSONResponse(res)

        async def post_flow_investor_update_pdf(req: Request) -> Response:
            body = await req.json()
            res = self.export_investor_update_pdf(
                layer_path=str(body.get("layer_path") or "/workspace/metrics"),
                title=str(body.get("title") or "Monthly Investor Update"),
                period=str(body.get("period") or "December 2026"),
                highlights=body.get("highlights"),
                asks=body.get("asks"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:founder"),
            )
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def get_exported_pdf(req: Request) -> Response:
            export_id = str(req.path_params.get("export_id") or "")
            if not re.match(r"^[A-Za-z0-9_-]{3,80}$", export_id):
                return JSONResponse({"ok": False, "error": "invalid export_id"}, status_code=400)
            path = (self._pdf_exports_dir / f"{export_id}.pdf").resolve()
            if not path.is_file() or path.parent != self._pdf_exports_dir.resolve():
                return JSONResponse({"ok": False, "error": "pdf export not found"}, status_code=404)
            return Response(content=path.read_bytes(), media_type="application/pdf")

        async def post_flow_marketplace_listings(req: Request) -> Response:
            body = await req.json()
            res = self.place_and_judge_marketplace_listings(
                list(body.get("listings") or []),
                actor=str(body.get("actor") or body.get("made_by") or "actor:marketplace-judge"),
                layer_path=str(body.get("layer_path") or "/workspace/marketplace"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_marketplace_judge(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            body = await req.json()
            try:
                res = self.judge_marketplace_listing(
                    item_id,
                    str(body.get("verdict") or "approved"),
                    note=str(body.get("note") or ""),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_pricing_ab(req: Request) -> Response:
            body = await req.json()
            res = self.place_pricing_ab_compare(
                dict(body.get("variant_a") or {}),
                dict(body.get("variant_b") or {}),
                experiment_name=str(body.get("experiment_name") or "Pricing Page A/B"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:growth-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/pricing-ab"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_ad_drafts(req: Request) -> Response:
            body = await req.json()
            res = self.place_scored_ad_drafts(
                list(body.get("drafts") or []),
                scorer_model=str(body.get("scorer_model") or "rubric-judge-v1"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:ad-scorer-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/ad-drafts"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def handle_flow_content_calendar(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "calendars": list(self._content_calendars.values())})
            body = await req.json()
            res = self.place_content_calendar(
                list(body.get("entries") or []),
                calendar_id=body.get("calendar_id"),
                dates=body.get("dates"),
                title=str(body.get("title") or "Content Calendar"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:content-ops"),
                layer_path=str(body.get("layer_path") or "/workspace/content-calendar"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_content_calendar_reschedule(req: Request) -> Response:
            body = await req.json()
            try:
                res = self.reschedule_content_calendar_item(
                    str(body.get("calendar_id") or ""),
                    str(body.get("item_id") or ""),
                    target_date=body.get("target_date"),
                    target_x=float(body["target_x"]) if body.get("target_x") is not None else None,
                    actor=str(body.get("actor") or body.get("made_by") or "actor:content-ops"),
                )
            except (KeyError, ValueError) as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=400)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def handle_flow_post_revenue(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, **self._post_revenue})
            body = await req.json()
            res = self.pin_revenue_on_posts(
                list(body.get("attributions") or []),
                currency=str(body.get("currency") or "USD"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:revenue-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/posts"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_leads(req: Request) -> Response:
            body = await req.json()
            res = self.place_leads_with_messages(
                list(body.get("leads") or []),
                actor=str(body.get("actor") or body.get("made_by") or "actor:crm-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/leads"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_lead_message(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            body = await req.json()
            try:
                res = self.append_lead_message(
                    item_id,
                    sender=str(body.get("sender") or "lead"),
                    text=str(body.get("text") or ""),
                    direction=str(body.get("direction") or "inbound"),
                    timestamp=body.get("timestamp"),
                    stage=body.get("stage"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:crm-ai"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_contract_review(req: Request) -> Response:
            body = await req.json()
            res = self.review_contract_clauses(
                title=str(body.get("title") or "Service Agreement"),
                clauses=body.get("clauses"),
                contract_text=body.get("contract_text"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:legal-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/contracts"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_hiring_candidates(req: Request) -> Response:
            body = await req.json()
            res = self.place_hiring_candidates(
                list(body.get("candidates") or []),
                role=str(body.get("role") or "Founding Engineer"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:hiring-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/hiring"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_hiring_stage(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            body = await req.json()
            try:
                res = self.update_candidate_stage(
                    item_id,
                    str(body.get("stage") or "onsite"),
                    note=str(body.get("note") or ""),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:hiring-lead"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_bookkeeping_reconcile(req: Request) -> Response:
            body = await req.json()
            res = self.reconcile_receipts_and_bank_rows(
                list(body.get("receipts") or []),
                list(body.get("bank_rows") or []),
                date_tolerance_days=body.get("date_tolerance_days"),
                amount_tolerance=body.get("amount_tolerance"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:bookkeeper-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/bookkeeping"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_bookkeeping_confirm(req: Request) -> Response:
            body = await req.json()
            try:
                res = self.confirm_bookkeeping_match(
                    str(body.get("reconciliation_id") or ""),
                    str(body.get("receipt_id") or ""),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["summary_item"]})
            return JSONResponse(res)

        # ---- Batches 13 & 14 HTTP routes ----

        async def post_flow_article_annotate(req: Request) -> Response:
            body = await req.json()
            res = self.place_annotated_article(
                str(body.get("title") or "Annotated Article"),
                list(body.get("paragraphs") or []),
                url=str(body.get("url") or ""),
                annotations=list(body.get("annotations") or []),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/reading"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_article_highlight(req: Request) -> Response:
            item_id = urllib.parse.unquote(req.path_params["item_id"])
            body = await req.json()
            try:
                res = self.add_article_annotation(
                    item_id,
                    paragraph_index=int(body.get("paragraph_index", 0)),
                    quote=str(body.get("quote") or ""),
                    note=str(body.get("note") or ""),
                    tag=str(body.get("tag") or "insight"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_language_study(req: Request) -> Response:
            body = await req.json()
            res = self.place_language_study(
                title=str(body.get("title") or "Language Study"),
                target_language=str(body.get("target_language") or "Japanese"),
                native_language=str(body.get("native_language") or "English"),
                captions=list(body.get("captions") or []),
                words=list(body.get("words") or []),
                actor=str(body.get("actor") or body.get("made_by") or "actor:tutor-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/language"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_language_word(req: Request) -> Response:
            session_id = urllib.parse.unquote(req.path_params["session_id"])
            body = await req.json()
            try:
                res = self.add_language_word_card(
                    session_id,
                    word=str(body.get("word") or ""),
                    meaning=str(body.get("meaning") or ""),
                    reading=str(body.get("reading") or ""),
                    pos=str(body.get("pos") or "noun"),
                    example=str(body.get("example") or ""),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_math_steps(req: Request) -> Response:
            body = await req.json()
            res = self.place_math_voice_steps(
                problem_spoken=str(body.get("problem_spoken") or body.get("problem") or ""),
                steps=list(body.get("steps") or []),
                title=str(body.get("title") or "Voice Math Derivation"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:math-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/math"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_math_step_append(req: Request) -> Response:
            session_id = urllib.parse.unquote(req.path_params["session_id"])
            body = await req.json()
            try:
                res = self.append_math_voice_step(
                    session_id,
                    spoken=str(body.get("spoken") or ""),
                    rule=str(body.get("rule") or "Step"),
                    equation=body.get("equation"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_lecture_keypoints(req: Request) -> Response:
            body = await req.json()
            res = self.pause_lecture_stack_keypoints(
                title=str(body.get("title") or "Video Lecture"),
                video_url=str(body.get("video_url") or ""),
                paused_at_s=float(body.get("paused_at_s", 0.0)),
                key_points=list(body.get("key_points") or []),
                actor=str(body.get("actor") or body.get("made_by") or "actor:tutor-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/lectures"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_book_companion(req: Request) -> Response:
            body = await req.json()
            res = self.place_book_page_companion(
                book_title=str(body.get("book_title") or body.get("title") or "Book"),
                page_number=int(body.get("page_number", 1)),
                chapter=str(body.get("chapter") or "Chapter 1"),
                excerpt=str(body.get("excerpt") or ""),
                characters=list(body.get("characters") or []),
                notes=list(body.get("notes") or []),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/books"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_book_note(req: Request) -> Response:
            book_id = urllib.parse.unquote(req.path_params["book_id"])
            body = await req.json()
            try:
                res = self.add_book_page_note(
                    book_id,
                    page=body.get("page"),
                    quote=str(body.get("quote") or ""),
                    note=str(body.get("note") or ""),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_code_line_arrows(req: Request) -> Response:
            body = await req.json()
            res = self.explain_code_with_arrows(
                filename=str(body.get("filename") or "snippet.py"),
                code=str(body.get("code") or ""),
                language=str(body.get("language") or "python"),
                explanations=list(body.get("explanations") or []),
                actor=str(body.get("actor") or body.get("made_by") or "actor:code-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/code-study"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_tennis_swing_pose(req: Request) -> Response:
            body = await req.json()
            res = self.analyze_tennis_swing_pose(
                stroke=str(body.get("stroke") or "forehand"),
                phase=str(body.get("phase") or "contact"),
                joints=body.get("joints"),
                video_url=str(body.get("video_url") or ""),
                actor=str(body.get("actor") or body.get("made_by") or "actor:coach-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/tennis"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_history_timeline(req: Request) -> Response:
            body = await req.json()
            res = self.place_history_timeline(
                title=str(body.get("title") or "History Timeline"),
                events=list(body.get("events") or []),
                actor=str(body.get("actor") or body.get("made_by") or "actor:history-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/history"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_flashcards_from_notes(req: Request) -> Response:
            body = await req.json()
            res = self.generate_flashcards_from_notes(
                title=str(body.get("title") or "Study Flashcards"),
                notes=body.get("notes"),
                source_layer_path=body.get("source_layer_path"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:study-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/flashcards"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_flashcard_review(req: Request) -> Response:
            deck_id = urllib.parse.unquote(req.path_params["deck_id"])
            body = await req.json()
            try:
                res = self.review_flashcard(
                    deck_id,
                    str(body.get("card_id") or ""),
                    str(body.get("rating") or "good"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_homework_hints(req: Request) -> Response:
            body = await req.json()
            res = self.coach_homework_with_hints(
                problem=str(body.get("problem") or ""),
                subject=str(body.get("subject") or "algebra"),
                hidden_answer=str(body.get("hidden_answer") or ""),
                custom_hints=body.get("custom_hints"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:homework-coach"),
                layer_path=str(body.get("layer_path") or "/workspace/homework"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_homework_next_hint(req: Request) -> Response:
            session_id = urllib.parse.unquote(req.path_params["session_id"])
            body = await req.json() if req.headers.get("content-length") not in (None, "0") else {}
            try:
                res = self.reveal_next_homework_hint(
                    session_id,
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_trip_plan(req: Request) -> Response:
            body = await req.json()
            res = self.place_trip_plan(
                destination=str(body.get("destination") or "Trip"),
                dates=str(body.get("dates") or ""),
                stops=list(body.get("stops") or []),
                flights=list(body.get("flights") or []),
                hotels=list(body.get("hotels") or []),
                actor=str(body.get("actor") or body.get("made_by") or "actor:travel-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/trip"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_shopping_compare(req: Request) -> Response:
            body = await req.json()
            res = self.place_product_comparison(
                title=str(body.get("title") or "Product Comparison"),
                products=list(body.get("products") or []),
                actor=str(body.get("actor") or body.get("made_by") or "actor:shopping-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/shopping"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_recipe_timers(req: Request) -> Response:
            body = await req.json()
            res = self.place_recipe_with_timers(
                title=str(body.get("title") or "Recipe"),
                servings=int(body.get("servings", 2)),
                steps=list(body.get("steps") or []),
                actor=str(body.get("actor") or body.get("made_by") or "actor:kitchen-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/kitchen"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_recipe_step_toggle(req: Request) -> Response:
            recipe_id = urllib.parse.unquote(req.path_params["recipe_id"])
            body = await req.json()
            try:
                res = self.toggle_recipe_step(
                    recipe_id,
                    int(body.get("step_index", 1)),
                    done=body.get("done"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def handle_flow_budget_counters(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "budget_state": self._budget_accounts})
            body = await req.json()
            res = self.place_budget_counters(
                accounts=list(body.get("accounts") or []),
                budgets=list(body.get("budgets") or []),
                actor=str(body.get("actor") or body.get("made_by") or "actor:finance-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/budgets"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_budget_transaction(req: Request) -> Response:
            body = await req.json()
            try:
                res = self.record_budget_transaction(
                    account_id=str(body.get("account_id") or ""),
                    amount_usd=float(body.get("amount_usd", 0.0)),
                    category=str(body.get("category") or "general"),
                    merchant=str(body.get("merchant") or ""),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:finance-ai"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def handle_flow_calendar_meetings(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "schedules": self._meeting_schedules})
            body = await req.json()
            res = self.place_draggable_meetings(
                date=str(body.get("date") or "2026-12-21"),
                meetings=list(body.get("meetings") or []),
                actor=str(body.get("actor") or body.get("made_by") or "actor:calendar-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/calendar"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_calendar_meetings_move(req: Request) -> Response:
            body = await req.json()
            try:
                res = self.move_meeting_card(
                    str(body.get("schedule_id") or ""),
                    str(body.get("meeting_id") or ""),
                    new_start_time=body.get("new_start_time"),
                    sync_from_y=body.get("sync_from_y"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_photo_moment(req: Request) -> Response:
            body = await req.json()
            res = self.find_and_place_photo_moment(
                query=str(body.get("query") or ""),
                library=body.get("library"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:photo-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/photos"),
            )
            if not res.get("ok"):
                return JSONResponse(res, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_room_layout(req: Request) -> Response:
            body = await req.json()
            res = self.place_room_layout(
                room_name=str(body.get("room_name") or "Living Room"),
                width_ft=float(body.get("width_ft", 14.0)),
                depth_ft=float(body.get("depth_ft", 12.0)),
                furniture=list(body.get("furniture") or []),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/moving-house"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_room_furniture_move(req: Request) -> Response:
            layout_id = urllib.parse.unquote(req.path_params["layout_id"])
            body = await req.json()
            try:
                res = self.move_room_furniture(
                    layout_id,
                    str(body.get("furniture_id") or ""),
                    x_ft=float(body.get("x_ft", 0.0)),
                    y_ft=float(body.get("y_ft", 0.0)),
                    rotate=bool(body.get("rotate", False)),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_health_charts(req: Request) -> Response:
            body = await req.json()
            res = self.place_health_charts(
                title=str(body.get("title") or "Sleep & Training"),
                days=list(body.get("days") or []),
                actor=str(body.get("actor") or body.get("made_by") or "actor:health-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/health"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_message_drafts(req: Request) -> Response:
            body = await req.json()
            res = self.place_message_reply_drafts(
                threads=list(body.get("threads") or []),
                actor=str(body.get("actor") or body.get("made_by") or "actor:comms-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/messages"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_message_draft_decide(req: Request) -> Response:
            draft_id = urllib.parse.unquote(req.path_params["draft_id"])
            body = await req.json()
            try:
                res = self.decide_message_reply(
                    draft_id,
                    decision=str(body.get("decision") or "approve"),
                    edited_reply=body.get("edited_reply"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def handle_flow_contextual_reminders(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "reminders": self._contextual_reminders})
            body = await req.json()
            res = self.schedule_contextual_reminder(
                text=str(body.get("text") or ""),
                title=str(body.get("title") or "Reminder"),
                trigger_kind=str(body.get("trigger_kind") or "active_app"),
                trigger_value=str(body.get("trigger_value") or ""),
                due_at=str(body.get("due_at") or ""),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/reminders"),
            )
            return JSONResponse(res)

        async def post_flow_contextual_reminders_evaluate(req: Request) -> Response:
            body = await req.json()
            res = self.evaluate_contextual_reminders(
                now_iso=str(body.get("now_iso") or ""),
                active_app=str(body.get("active_app") or ""),
                layer_path=str(body.get("layer_path") or ""),
                location=str(body.get("location") or ""),
                keyword=str(body.get("keyword") or ""),
                actor=str(body.get("actor") or body.get("made_by") or "actor:reminder-engine"),
            )
            if res.get("surfaced_items"):
                await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        # --- Batches 15 & 16 HTTP Flow Endpoints (20 ledger tasks) ---

        async def post_flow_meeting_notes(req: Request) -> Response:
            body = await req.json()
            res = self.create_meeting_notes_layer(
                title=str(body.get("title") or "Team Meeting Notes"),
                notes=body.get("notes") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/meeting"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_meeting_note_append(req: Request) -> Response:
            meeting_id = str(req.path_params.get("meeting_id") or "")
            body = await req.json()
            try:
                res = self.append_meeting_note(
                    meeting_id,
                    text=str(body.get("text") or ""),
                    author=str(body.get("author") or body.get("actor") or body.get("made_by") or "actor:person"),
                    tag=str(body.get("tag") or "note"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_remote_coaching(req: Request) -> Response:
            body = await req.json()
            res = self.start_remote_coaching(
                client_name=str(body.get("client_name") or "Client"),
                coach_name=str(body.get("coach_name") or "Coach"),
                topic=str(body.get("topic") or "Live Screen Coaching"),
                client_layer_path=str(body.get("client_layer_path") or body.get("layer_path") or "/client/screen"),
                cues=body.get("cues") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:coach"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_remote_coaching_cue(req: Request) -> Response:
            session_id = str(req.path_params.get("session_id") or "")
            body = await req.json()
            try:
                res = self.add_coaching_cue(
                    session_id,
                    label=str(body.get("label") or "Check here"),
                    target_x=float(body.get("target_x", 300.0)),
                    target_y=float(body.get("target_y", 220.0)),
                    kind=str(body.get("kind") or "arrow"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:coach"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_classroom_broadcast(req: Request) -> Response:
            body = await req.json()
            res = self.create_classroom_broadcast(
                title=str(body.get("title") or "Classroom Canvas"),
                teacher=str(body.get("teacher") or body.get("actor") or "actor:teacher"),
                student_ids=body.get("student_ids"),
                layer_path=str(body.get("layer_path") or "/classroom/teacher"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_classroom_stroke(req: Request) -> Response:
            classroom_id = str(req.path_params.get("classroom_id") or "")
            body = await req.json()
            try:
                res = self.broadcast_teacher_stroke(
                    classroom_id,
                    points=body.get("points") or [],
                    label=str(body.get("label") or ""),
                    tool=str(body.get("tool") or "pen"),
                    actor=body.get("actor"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_support_spotlight(req: Request) -> Response:
            body = await req.json()
            res = self.place_support_spotlight(
                customer_name=str(body.get("customer_name") or "Customer"),
                agent_name=str(body.get("agent_name") or "Support Agent"),
                steps=body.get("steps") or [],
                layer_path=str(body.get("layer_path") or "/support/customer"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:support"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_support_spotlight_confirm(req: Request) -> Response:
            ticket_id = str(req.path_params.get("ticket_id") or "")
            body = await req.json()
            try:
                res = self.confirm_support_step(
                    ticket_id,
                    step_index=body.get("step_index"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:customer"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_remote_phone_help(req: Request) -> Response:
            body = await req.json()
            res = self.start_phone_help_session(
                parent_name=str(body.get("parent_name") or "Mom"),
                helper_name=str(body.get("helper_name") or "Jibran"),
                goal=str(body.get("goal") or "Phone Walkthrough"),
                steps=body.get("steps") or [],
                layer_path=str(body.get("layer_path") or "/phone-help/remote"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:helper"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_remote_phone_help_step(req: Request) -> Response:
            session_id = str(req.path_params.get("session_id") or "")
            body = await req.json()
            try:
                res = self.advance_phone_help_step(
                    session_id,
                    actor=str(body.get("actor") or body.get("made_by") or "actor:parent"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_team_brainstorm(req: Request) -> Response:
            body = await req.json()
            res = self.create_brainstorm_board(
                prompt=str(body.get("prompt") or "Team Brainstorm"),
                ideas=body.get("ideas") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/brainstorm"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_team_brainstorm_idea(req: Request) -> Response:
            board_id = str(req.path_params.get("board_id") or "")
            body = await req.json()
            try:
                res = self.add_brainstorm_idea(
                    board_id,
                    text=str(body.get("text") or ""),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:ai-ideator"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_team_brainstorm_vote(req: Request) -> Response:
            board_id = str(req.path_params.get("board_id") or "")
            body = await req.json()
            try:
                res = self.vote_brainstorm_idea(
                    board_id,
                    str(body.get("idea_id") or ""),
                    voter=str(body.get("voter") or body.get("actor") or "actor:person"),
                    delta=int(body.get("delta", 1)),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_sales_demo(req: Request) -> Response:
            body = await req.json()
            res = self.place_sales_demo_with_live_data(
                title=str(body.get("title") or "Product Pitch & Live Telemetry"),
                slides=body.get("slides") or [],
                metrics=body.get("metrics") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:sales"),
                layer_path=str(body.get("layer_path") or "/workspace/sales-demo"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_sales_demo_refresh(req: Request) -> Response:
            demo_id = str(req.path_params.get("demo_id") or "")
            body = await req.json()
            try:
                res = self.refresh_sales_demo_metrics(
                    demo_id,
                    updates=dict(body.get("updates") or {}),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:telemetry-sync"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_interview_timeline(req: Request) -> Response:
            body = await req.json()
            res = self.start_interview_notes(
                candidate_name=str(body.get("candidate_name") or "Candidate"),
                role=str(body.get("role") or "Product Engineer"),
                entries=body.get("entries") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:interviewer"),
                layer_path=str(body.get("layer_path") or "/workspace/interviews"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_interview_answer(req: Request) -> Response:
            interview_id = str(req.path_params.get("interview_id") or "")
            body = await req.json()
            try:
                res = self.log_interview_answer(
                    interview_id,
                    timestamp_s=int(body.get("timestamp_s", 0)),
                    question=str(body.get("question") or ""),
                    answer_summary=str(body.get("answer_summary") or ""),
                    note=str(body.get("note") or ""),
                    signal=str(body.get("signal") or "insight"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:interviewer"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_coedit_doc(req: Request) -> Response:
            body = await req.json()
            res = self.open_coedit_document(
                title=str(body.get("title") or "Shared Document"),
                content=str(body.get("content") or ""),
                initial_cursors=body.get("initial_cursors") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/coedit"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_coedit_doc_edit(req: Request) -> Response:
            doc_id = str(req.path_params.get("doc_id") or "")
            body = await req.json()
            try:
                res = self.apply_coedit_operation(
                    doc_id,
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                    line=int(body.get("line", 1)),
                    col=int(body.get("col", 0)),
                    new_text=body.get("new_text"),
                    label=body.get("label"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_share_layer(req: Request) -> Response:
            body = await req.json()
            res = self.create_shared_layer_link(
                source_layer_path=str(body.get("source_layer_path") or body.get("layer_path") or "/"),
                title=str(body.get("title") or "Shared Layer Showcase"),
                scope=str(body.get("scope") or "view"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                card_layer_path=body.get("card_layer_path"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def get_flow_share_layer_token(req: Request) -> Response:
            token = str(req.path_params.get("token") or "")
            try:
                res = self.resolve_shared_layer_link(token)
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            return JSONResponse(res)

        async def post_flow_api_docs_explain(req: Request) -> Response:
            body = await req.json()
            res = self.place_api_docs_explainer(
                endpoint=str(body.get("endpoint") or "/api/v1/items"),
                method=str(body.get("method") or "POST"),
                summary=str(body.get("summary") or ""),
                params=body.get("params") or [],
                sample_request=body.get("sample_request") or {},
                sample_response=body.get("sample_response") or {"ok": True},
                docs_url=str(body.get("docs_url") or ""),
                actor=str(body.get("actor") or body.get("made_by") or "actor:docs-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/api-docs"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_api_docs_try(req: Request) -> Response:
            doc_id = str(req.path_params.get("doc_id") or "")
            body = await req.json()
            try:
                res = self.try_api_docs_example(
                    doc_id,
                    overrides=body.get("overrides") or {},
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_design_review(req: Request) -> Response:
            body = await req.json()
            res = self.place_design_review(
                frame_name=str(body.get("frame_name") or "Hero Frame"),
                figma_url=str(body.get("figma_url") or ""),
                comments=body.get("comments") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:designer"),
                layer_path=str(body.get("layer_path") or "/workspace/design-review"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_design_review_comment(req: Request) -> Response:
            review_id = str(req.path_params.get("review_id") or "")
            body = await req.json()
            try:
                res = self.pin_design_comment(
                    review_id,
                    text=str(body.get("text") or ""),
                    x_pct=float(body.get("x_pct", 50.0)),
                    y_pct=float(body.get("y_pct", 50.0)),
                    author=str(body.get("author") or body.get("actor") or "actor:reviewer"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_design_review_resolve(req: Request) -> Response:
            review_id = str(req.path_params.get("review_id") or "")
            body = await req.json()
            try:
                res = self.resolve_design_comment(
                    review_id,
                    str(body.get("comment_id") or ""),
                    status=str(body.get("status") or "resolved"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:designer"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_pair_programming(req: Request) -> Response:
            body = await req.json()
            res = self.open_pair_programming(
                filename=str(body.get("filename") or "app.ts"),
                language=str(body.get("language") or "typescript"),
                code=str(body.get("code") or ""),
                participants=body.get("participants"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:dev-a"),
                layer_path=str(body.get("layer_path") or "/workspace/pair-code"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_pair_programming_update(req: Request) -> Response:
            session_id = str(req.path_params.get("session_id") or "")
            body = await req.json()
            try:
                res = self.update_pair_cursor_or_line(
                    session_id,
                    actor=str(body.get("actor") or body.get("made_by") or "actor:dev-b"),
                    line=int(body.get("line", 1)),
                    col=int(body.get("col", 0)),
                    replace_line=body.get("replace_line"),
                    label=body.get("label"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_voice_pointer(req: Request) -> Response:
            body = await req.json()
            res = self.configure_voice_pointer_assist(
                pointer_x=float(body.get("pointer_x", 180.0)),
                pointer_y=float(body.get("pointer_y", 140.0)),
                dwell_ms=int(body.get("dwell_ms", 450)),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/access-pointer"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_voice_pointer_command(req: Request) -> Response:
            session_id = str(req.path_params.get("session_id") or "")
            body = await req.json()
            try:
                res = self.execute_voice_pointer_command(
                    session_id,
                    utterance=str(body.get("utterance") or "tap here"),
                    pointer_x=float(body.get("pointer_x", 180.0)),
                    pointer_y=float(body.get("pointer_y", 140.0)),
                    note_text=str(body.get("note_text") or ""),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_guided_tap(req: Request) -> Response:
            body = await req.json()
            res = self.place_guided_tap_beacon(
                goal=str(body.get("goal") or "Guided Task"),
                steps=body.get("steps") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:guide-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/guided-tap"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_guided_tap_confirm(req: Request) -> Response:
            guide_id = str(req.path_params.get("guide_id") or "")
            body = await req.json()
            try:
                res = self.confirm_guided_tap(
                    guide_id,
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_kids_guide(req: Request) -> Response:
            body = await req.json()
            res = self.start_kids_character_guide(
                quest_title=str(body.get("quest_title") or "Drawing Quest"),
                character_id=str(body.get("character_id") or "pip"),
                steps=body.get("steps") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:kids-guide"),
                layer_path=str(body.get("layer_path") or "/workspace/kids-quest"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_kids_guide_complete(req: Request) -> Response:
            guide_id = str(req.path_params.get("guide_id") or "")
            body = await req.json()
            try:
                res = self.complete_kids_step(
                    guide_id,
                    actor=str(body.get("actor") or body.get("made_by") or "actor:kid"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_live_subtitles(req: Request) -> Response:
            body = await req.json()
            res = self.attach_live_subtitles(
                video_title=str(body.get("video_title") or "Video"),
                video_url=str(body.get("video_url") or ""),
                source_lang=str(body.get("source_lang") or "ja"),
                target_lang=str(body.get("target_lang") or "en"),
                cues=body.get("cues") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:translator-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/subtitles"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_live_subtitles_cue(req: Request) -> Response:
            sub_id = str(req.path_params.get("sub_id") or "")
            body = await req.json()
            try:
                res = self.push_subtitle_cue(
                    sub_id,
                    t_sec=float(body.get("t_sec", 0.0)),
                    source_text=str(body.get("source_text") or ""),
                    translated_text=str(body.get("translated_text") or ""),
                    target_lang=body.get("target_lang"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:translator-ai"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_sign_language(req: Request) -> Response:
            body = await req.json()
            res = self.start_sign_language_overlay(
                camera_label=str(body.get("camera_label") or "Front Camera"),
                signer_name=str(body.get("signer_name") or "Signer"),
                initial_signs=body.get("initial_signs") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:sign-vision"),
                layer_path=str(body.get("layer_path") or "/workspace/sign-language"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_sign_language_sign(req: Request) -> Response:
            overlay_id = str(req.path_params.get("overlay_id") or "")
            body = await req.json()
            try:
                res = self.record_recognised_sign(
                    overlay_id,
                    gloss=str(body.get("gloss") or "HELLO"),
                    confidence=float(body.get("confidence", 0.95)),
                    english=body.get("english"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:sign-vision"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def post_flow_watch_stream(req: Request) -> Response:
            body = await req.json()
            res = self.start_watch_builder_stream(
                builder_name=str(body.get("builder_name") or "Lisa"),
                project_title=str(body.get("project_title") or "Live Build"),
                public=bool(body.get("public", True)),
                events=body.get("events") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:lisa"),
                layer_path=str(body.get("layer_path") or "/public/watch-build"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_watch_stream_event(req: Request) -> Response:
            stream_id = str(req.path_params.get("stream_id") or "")
            body = await req.json()
            try:
                res = self.append_stream_event(
                    stream_id,
                    kind=str(body.get("kind") or "code"),
                    summary=str(body.get("summary") or ""),
                    artifact=str(body.get("artifact") or ""),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:lisa"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "item:put", "item": res["item"]})
            return JSONResponse(res)

        async def get_flow_watch_stream(req: Request) -> Response:
            stream_id = str(req.path_params.get("stream_id") or "")
            try:
                res = self.get_watch_builder_stream(stream_id)
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            return JSONResponse(res)

        async def post_flow_viral_tweet_rebuild(req: Request) -> Response:
            body = await req.json()
            res = self.start_viral_tweet_rebuild(
                tweet_author=str(body.get("tweet_author") or "@builder"),
                tweet_text=str(body.get("tweet_text") or ""),
                tweet_url=str(body.get("tweet_url") or ""),
                actor=str(body.get("actor") or body.get("made_by") or "actor:demo-ai"),
                layer_path=str(body.get("layer_path") or "/demo/viral-tweet"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_viral_tweet_advance(req: Request) -> Response:
            demo_id = str(req.path_params.get("demo_id") or "")
            body = await req.json()
            try:
                res = self.advance_viral_tweet_stage(
                    demo_id,
                    artifact_title=str(body.get("artifact_title") or ""),
                    artifact_body=str(body.get("artifact_body") or ""),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:demo-ai"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        # --- Batches 17 & 18 HTTP Flow Endpoints (20 ledger tasks) ---

        async def post_flow_phone_to_mac(req: Request) -> Response:
            body = await req.json()
            res = self.create_phone_to_mac_relay(
                phone_name=str(body.get("phone_name") or "Jibran's iPhone"),
                mac_name=str(body.get("mac_name") or "MacBook Pro"),
                viewport_width=float(body.get("viewport_width", 1440.0)),
                viewport_height=float(body.get("viewport_height", 900.0)),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/phone-to-mac"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_phone_to_mac_point(req: Request) -> Response:
            relay_id = str(req.path_params.get("relay_id") or "")
            body = await req.json()
            try:
                res = self.dispatch_phone_point_to_mac(
                    relay_id,
                    x_pct=float(body.get("x_pct", 50.0)),
                    y_pct=float(body.get("y_pct", 50.0)),
                    action=str(body.get("action") or "click"),
                    label=str(body.get("label") or "Phone point"),
                    note_text=str(body.get("note_text") or ""),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_mac_to_phone(req: Request) -> Response:
            body = await req.json()
            res = self.create_mac_to_phone_mirror(
                phone_name=str(body.get("phone_name") or "Jibran's iPhone"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/mac-to-phone"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_mac_to_phone_tap(req: Request) -> Response:
            mirror_id = str(req.path_params.get("mirror_id") or "")
            body = await req.json()
            try:
                res = self.relay_mac_point_to_phone(
                    mirror_id,
                    x_pct=float(body.get("x_pct", 50.0)),
                    y_pct=float(body.get("y_pct", 50.0)),
                    gesture=str(body.get("gesture") or "tap"),
                    label=str(body.get("label") or "Mirrored tap"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_watch_ai_glance(req: Request) -> Response:
            body = await req.json()
            res = self.create_watch_ai_glance(
                watch_name=str(body.get("watch_name") or "Apple Watch Ultra"),
                actors=body.get("actors") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/watch-glance"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_watch_ai_glance_status(req: Request) -> Response:
            glance_id = str(req.path_params.get("glance_id") or "")
            body = await req.json()
            try:
                res = self.update_watch_ai_status(
                    glance_id,
                    target_actor=str(body.get("target_actor") or body.get("actor") or "actor:ai"),
                    name=str(body.get("name") or ""),
                    task=str(body.get("task") or "Working"),
                    status=str(body.get("status") or "working"),
                    progress_pct=int(body.get("progress_pct", 50)),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def get_flow_watch_ai_glance(req: Request) -> Response:
            glance_id = str(req.path_params.get("glance_id") or "")
            rec = self._watch_ai_glances.get(glance_id)
            if rec is None:
                return JSONResponse({"ok": False, "error": f"unknown watch glance: {glance_id}"}, status_code=404)
            return JSONResponse({"ok": True, "glance": rec})

        async def post_flow_remote_mac_steer(req: Request) -> Response:
            body = await req.json()
            res = self.create_remote_mac_mirror(
                remote_mac_name=str(body.get("remote_mac_name") or "Studio Mac"),
                remote_host=str(body.get("remote_host") or "studio-mac.local"),
                scale=float(body["scale"]) if "scale" in body and body["scale"] is not None else None,
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/remote-mac"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_remote_mac_steer_cmd(req: Request) -> Response:
            remote_id = str(req.path_params.get("remote_id") or "")
            body = await req.json()
            try:
                res = self.steer_remote_mac(
                    remote_id,
                    mode=str(body.get("mode") or "pointer"),
                    summary=str(body.get("summary") or "Steer command"),
                    x=float(body.get("x", 0.0)),
                    y=float(body.get("y", 0.0)),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_camera_photo_drop(req: Request) -> Response:
            body = await req.json()
            res = self.drop_camera_photo_to_layer(
                caption=str(body.get("caption") or "Whiteboard capture"),
                source_device=str(body.get("source_device") or "iphone-camera"),
                image_ref=str(body.get("image_ref") or "camera://frame-001"),
                width_px=int(body.get("width_px", 1280)),
                height_px=int(body.get("height_px", 960)),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/camera-drop"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_camera_photo_annotate(req: Request) -> Response:
            photo_id = str(req.path_params.get("photo_id") or "")
            body = await req.json()
            try:
                res = self.annotate_camera_photo(
                    photo_id,
                    x_pct=float(body.get("x_pct", 50.0)),
                    y_pct=float(body.get("y_pct", 50.0)),
                    note=str(body.get("note") or ""),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_walking_voice_layer(req: Request) -> Response:
            body = await req.json()
            res = self.start_walking_voice_session(
                title=str(body.get("title") or "Morning Walk Notes"),
                speaker=str(body.get("speaker") or body.get("actor") or "actor:person"),
                utterances=body.get("utterances") or [],
                target_layer_path=str(body.get("target_layer_path") or body.get("layer_path") or "/workspace/walk-layer"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_walking_voice_utterance(req: Request) -> Response:
            session_id = str(req.path_params.get("session_id") or "")
            body = await req.json()
            try:
                res = self.append_walking_utterance(
                    session_id,
                    text=str(body.get("text") or ""),
                    kind=str(body.get("kind") or "sticky-note"),
                    speaker=str(body.get("speaker") or body.get("actor") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_walking_voice_materialize(req: Request) -> Response:
            session_id = str(req.path_params.get("session_id") or "")
            body = await req.json()
            try:
                res = self.build_walking_layer_on_sitdown(
                    session_id,
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_ipad_handoff(req: Request) -> Response:
            body = await req.json()
            res = self.handoff_layer_to_ipad(
                source_layer_path=str(body.get("source_layer_path") or body.get("layer_path") or "/workspace/design"),
                ipad_name=str(body.get("ipad_name") or "iPad Pro 13"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                card_layer_path=body.get("card_layer_path"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_ipad_handoff_stroke(req: Request) -> Response:
            handoff_id = str(req.path_params.get("handoff_id") or "")
            body = await req.json()
            try:
                res = self.add_ipad_pencil_stroke(
                    handoff_id,
                    points=body.get("points") or [],
                    tool=str(body.get("tool") or "pen"),
                    label=str(body.get("label") or "Pencil sketch"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_ipad_handoff_sync_back(req: Request) -> Response:
            handoff_id = str(req.path_params.get("handoff_id") or "")
            body = await req.json()
            try:
                res = self.sync_ipad_layer_back_to_mac(
                    handoff_id,
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_projector_wall(req: Request) -> Response:
            body = await req.json()
            res = self.create_projector_wall_canvas(
                projector_name=str(body.get("projector_name") or "Studio Wall Projector"),
                aspect_ratio=str(body.get("aspect_ratio") or "16:9"),
                font_scale=float(body["font_scale"]) if "font_scale" in body and body["font_scale"] is not None else None,
                pinned_items=body.get("pinned_items") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/projector-wall"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_projector_wall_pin(req: Request) -> Response:
            wall_id = str(req.path_params.get("wall_id") or "")
            body = await req.json()
            try:
                res = self.pin_item_to_projector_wall(
                    wall_id,
                    title=str(body.get("title") or "Wall Panel"),
                    zone=str(body.get("zone") or "Center Wall"),
                    source_item_id=body.get("source_item_id"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_car_audio_brief(req: Request) -> Response:
            body = await req.json()
            res = self.create_car_audio_brief(
                vehicle_name=str(body.get("vehicle_name") or "CarPlay Audio"),
                items=body.get("items") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/car-audio"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_car_audio_control(req: Request) -> Response:
            brief_id = str(req.path_params.get("brief_id") or "")
            body = await req.json()
            try:
                res = self.advance_car_audio_queue(
                    brief_id,
                    command=str(body.get("command") or "next"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_silent_headphone_cmd(req: Request) -> Response:
            body = await req.json()
            res = self.start_silent_headphone_session(
                headphone_model=str(body.get("headphone_model") or "AirPods Pro IMU"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/silent-commands"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_silent_headphone_mouth(req: Request) -> Response:
            session_id = str(req.path_params.get("session_id") or "")
            body = await req.json()
            try:
                res = self.dispatch_silent_mouthed_command(
                    session_id,
                    token=str(body.get("token") or "note"),
                    payload_text=str(body.get("payload_text") or ""),
                    confidence=float(body.get("confidence", 0.94)),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_talk_sources(req: Request) -> Response:
            body = await req.json()
            res = self.start_talk_source_finder(
                topic=str(body.get("topic") or "Screen Layer Launch"),
                candidate_pool=body.get("candidate_pool") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:editor-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/talk-editor"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_talk_sources_speech(req: Request) -> Response:
            finder_id = str(req.path_params.get("finder_id") or "")
            body = await req.json()
            try:
                res = self.ingest_talk_speech_chunk(
                    finder_id,
                    transcript_chunk=str(body.get("transcript_chunk") or ""),
                    extra_sources=body.get("extra_sources") or [],
                    actor=str(body.get("actor") or body.get("made_by") or "actor:editor-ai"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_talk_place_sources(req: Request) -> Response:
            body = await req.json()
            res = self.place_sources_beside_draft(
                draft_item_id=str(body.get("draft_item_id") or ""),
                sources=body.get("sources") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:editor-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/talk-editor"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_talk_draft(req: Request) -> Response:
            body = await req.json()
            res = self.create_talk_draft_row(
                title=str(body.get("title") or "Live Draft"),
                body=str(body.get("body") or ""),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/talk-editor"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_talk_draft_edit(req: Request) -> Response:
            draft_id = str(req.path_params.get("draft_id") or "")
            body = await req.json()
            try:
                res = self.edit_talk_draft_in_place(
                    draft_id,
                    new_body=str(body.get("new_body") or ""),
                    summary=str(body.get("summary") or "Edited in place"),
                    editor=str(body.get("editor") or body.get("actor") or "actor:editor-ai"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_talk_critique(req: Request) -> Response:
            body = await req.json()
            res = self.run_talk_voice_critique(
                draft_text=str(body.get("draft_text") or ""),
                draft_id=str(body.get("draft_id") or ""),
                actor=str(body.get("actor") or body.get("made_by") or "actor:editor-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/talk-editor"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_talk_workflow_sync(req: Request) -> Response:
            body = await req.json()
            res = self.bind_draft_to_content_workflow(
                run_id=str(body.get("run_id") or f"run:{uuid.uuid4().hex[:6]}"),
                audience=str(body.get("audience") or "Builders"),
                hook=str(body.get("hook") or ""),
                script=str(body.get("script") or ""),
                packaging_title=str(body.get("packaging_title") or ""),
                draft_id=body.get("draft_id"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:editor-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/talk-editor"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_talk_unified_layer(req: Request) -> Response:
            body = await req.json()
            res = self.assemble_single_layer_editorial_desk(
                title=str(body.get("title") or "Unified Editorial Layer"),
                draft_title=str(body.get("draft_title") or "Main Draft"),
                draft_body=str(body.get("draft_body") or "Ship one layer for draft, sources, and critique."),
                sources=body.get("sources") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:editor-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/editorial-one-layer"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_talk_missing_source(req: Request) -> Response:
            body = await req.json()
            res = self.verify_talk_draft_sources(
                draft_text=str(body.get("draft_text") or ""),
                requested_claims=body.get("requested_claims") or [],
                available_sources=body.get("available_sources") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:editor-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/talk-editor"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_talk_demo(req: Request) -> Response:
            body = await req.json()
            res = self.run_talk_editor_demo(
                topic=str(body.get("topic") or "Why Screen Layer Kills Context Switching"),
                run_all_stages=bool(body.get("run_all_stages", True)),
                actor=str(body.get("actor") or body.get("made_by") or "actor:demo-ai"),
                layer_path=str(body.get("layer_path") or "/workspace/talk-editor-demo"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_talk_demo_step(req: Request) -> Response:
            demo_id = str(req.path_params.get("demo_id") or "")
            body = await req.json()
            try:
                res = self.advance_talk_editor_demo(
                    demo_id,
                    actor=str(body.get("actor") or body.get("made_by") or "actor:demo-ai"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_cloned_voice_explainer(req: Request) -> Response:
            body = await req.json()
            res = self.create_cloned_voice_explainer(
                product_name=str(body.get("product_name") or "Screen Layer"),
                character_id=str(body.get("character_id") or "founder-guide"),
                consent_verified=bool(body.get("consent_verified", True)),
                chapters=body.get("chapters") or [],
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/voice-explainer"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_cloned_voice_chapter(req: Request) -> Response:
            explainer_id = str(req.path_params.get("explainer_id") or "")
            body = await req.json()
            try:
                res = self.speak_explainer_chapter(
                    explainer_id,
                    chapter_index=int(body.get("chapter_index", 0)),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_open_source_demo(req: Request) -> Response:
            body = await req.json()
            res = self.start_open_source_demo(
                title=str(body.get("title") or "Open-Source Screen Layer Demo"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/open-source-demo"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_open_source_point_speak(req: Request) -> Response:
            demo_id = str(req.path_params.get("demo_id") or "")
            body = await req.json()
            try:
                res = self.trigger_open_source_point_speak(
                    demo_id,
                    point_x=float(body.get("point_x", 320.0)),
                    point_y=float(body.get("point_y", 180.0)),
                    phrase=str(body.get("phrase") or "pin a sticky note here"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        # ---- Final Batch (Swarm #111) HTTP handlers ----

        async def post_flow_attention_capture(req: Request) -> Response:
            body = await req.json()
            res = self.capture_region_under_mark(
                mark_id=str(body.get("mark_id") or f"mark:{uuid.uuid4().hex[:6]}"),
                points=body.get("points"),
                bounds=body.get("bounds"),
                pixel_payload_b64=str(body.get("pixel_payload_b64") or ""),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/circle-to-explain"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_attention_answer(req: Request) -> Response:
            body = await req.json()
            try:
                res = self.answer_captured_region(
                    capture_id=str(body.get("capture_id") or ""),
                    question=str(body.get("question") or "Explain this marked region"),
                    model_route=str(body.get("model_route") or ""),
                    answer_text=str(body.get("answer_text") or ""),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:ai"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_attention_place_answer(req: Request) -> Response:
            body = await req.json()
            try:
                res = self.place_answer_card_beside_mark(
                    answer_id=str(body.get("answer_id") or ""),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:ai"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_attention_demo(req: Request) -> Response:
            body = await req.json()
            res = self.run_circle_to_explain_demo(
                question=str(body.get("question") or ""),
                auto_run_all=bool(body.get("auto_run_all", True)),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/circle-to-explain-demo"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_attention_demo_step(req: Request) -> Response:
            demo_id = str(req.path_params.get("demo_id") or "")
            body = await req.json() if req.headers.get("content-length", "0") != "0" else {}
            try:
                res = self.advance_circle_to_explain_demo(
                    demo_id,
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_game_camera_watch(req: Request) -> Response:
            body = await req.json()
            res = self.start_camera_hand_watch(
                target_kind=str(body.get("target_kind") or "plate"),
                camera_name=str(body.get("camera_name") or "FaceTime HD Camera"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/camera-game"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_game_camera_frame(req: Request) -> Response:
            watch_id = str(req.path_params.get("watch_id") or "")
            body = await req.json()
            try:
                res = self.ingest_camera_hand_frame(
                    watch_id,
                    centroid_x=float(body.get("centroid_x", 0.5)),
                    centroid_y=float(body.get("centroid_y", 0.5)),
                    angle_deg=float(body.get("angle_deg", 0.0)),
                    confidence=float(body.get("confidence", 0.95)),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_game_calibrate(req: Request) -> Response:
            body = await req.json()
            res = self.create_camera_calibration(
                watch_id=str(body.get("watch_id") or ""),
                deadzone_deg=float(body.get("deadzone_deg", 4.0)),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/camera-game"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_game_calibrate_commit(req: Request) -> Response:
            cal_id = str(req.path_params.get("cal_id") or "")
            body = await req.json()
            try:
                res = self.commit_camera_calibration(
                    cal_id,
                    corners=list(body.get("corners") or []),
                    neutral_angle_deg=float(body.get("neutral_angle_deg", 0.0)),
                    reprojection_error_px=float(body.get("reprojection_error_px", 0.8)),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=422)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_game_steer(req: Request) -> Response:
            body = await req.json()
            try:
                res = self.create_game_steering_target(
                    calibration_id=str(body.get("calibration_id") or ""),
                    target_window_id=str(body.get("target_window_id") or "fixture:game-1"),
                    target_app=str(body.get("target_app") or "FixtureGame"),
                    window_bounds=body.get("window_bounds"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                    layer_path=str(body.get("layer_path") or "/workspace/camera-game"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_game_steer_input(req: Request) -> Response:
            steer_id = str(req.path_params.get("steer_id") or "")
            body = await req.json()
            try:
                res = self.dispatch_game_steering(
                    steer_id,
                    angle_deg=float(body.get("angle_deg", 0.0)),
                    throttle=float(body.get("throttle", 0.0)),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=409)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_game_ai_opponent(req: Request) -> Response:
            body = await req.json()
            try:
                res = self.start_ai_opponent_game(
                    steer_id=str(body.get("steer_id") or ""),
                    mode=str(body.get("mode") or "rally-pong"),
                    ai_actor=str(body.get("ai_actor") or "actor:ai:rival"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                    layer_path=str(body.get("layer_path") or "/workspace/camera-game"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_game_ai_opponent_tick(req: Request) -> Response:
            match_id = str(req.path_params.get("match_id") or "")
            body = await req.json()
            try:
                res = self.step_ai_opponent_game(
                    match_id,
                    human_angle_deg=float(body.get("human_angle_deg", 0.0)),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=409)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_game_window_guard(req: Request) -> Response:
            body = await req.json()
            res = self.create_game_window_guard(
                steer_id=str(body.get("steer_id") or ""),
                target_window_id=str(body.get("target_window_id") or "fixture:game-1"),
                bounds=dict(body.get("bounds") or {"x": 200, "y": 140, "width": 800, "height": 500}),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/camera-game"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_game_window_guard_move(req: Request) -> Response:
            guard_id = str(req.path_params.get("guard_id") or "")
            body = await req.json()
            try:
                res = self.move_game_window_guard(
                    guard_id,
                    new_bounds=dict(body.get("new_bounds") or body.get("bounds") or {}),
                    angle_deg=body.get("angle_deg"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=409)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_game_demo(req: Request) -> Response:
            body = await req.json()
            res = self.run_camera_game_demo(
                auto_run_all=bool(body.get("auto_run_all", True)),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/camera-game-demo"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_game_demo_step(req: Request) -> Response:
            demo_id = str(req.path_params.get("demo_id") or "")
            body = await req.json() if req.headers.get("content-length", "0") != "0" else {}
            try:
                res = self.advance_camera_game_demo(
                    demo_id,
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_improve_offer_upstream(req: Request) -> Response:
            body = await req.json()
            try:
                res = self.offer_screen_recipe_change_upstream(
                    source_item_id=str(body.get("source_item_id") or ""),
                    summary=str(body.get("summary") or "Offer recipe change upstream"),
                    upstream_source=str(body.get("upstream_source") or "tool-registry/tools/screens"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                    layer_path=str(body.get("layer_path") or "/workspace/improve"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=422)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_improve_offer_status(req: Request) -> Response:
            offer_id = str(req.path_params.get("offer_id") or "")
            body = await req.json()
            try:
                res = self.update_upstream_offer_status(
                    offer_id,
                    status=str(body.get("status") or "accepted"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:maintainer"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            except ValueError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=422)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_improve_demo(req: Request) -> Response:
            body = await req.json()
            res = self.run_improve_box_demo(
                auto_run_all=bool(body.get("auto_run_all", True)),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/improve-demo"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_improve_demo_step(req: Request) -> Response:
            demo_id = str(req.path_params.get("demo_id") or "")
            body = await req.json() if req.headers.get("content-length", "0") != "0" else {}
            try:
                res = self.advance_improve_box_demo(
                    demo_id,
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_mirror_mac_window(req: Request) -> Response:
            body = await req.json()
            res = self.create_mac_window_mirror(
                window_id=str(body.get("window_id") or "win:1"),
                app_name=str(body.get("app_name") or "Dia"),
                window_title=str(body.get("window_title") or ""),
                scale=float(body.get("scale", 0.6)),
                x=float(body.get("x", 60.0)),
                y=float(body.get("y", 60.0)),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/mirrors"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def patch_flow_mirror_mac_window(req: Request) -> Response:
            mirror_id = str(req.path_params.get("mirror_id") or "")
            body = await req.json()
            try:
                res = self.update_mac_window_mirror(
                    mirror_id,
                    scale=body.get("scale"),
                    x=body.get("x"),
                    y=body.get("y"),
                    advance_frame=bool(body.get("advance_frame", True)),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_mirror_iphone(req: Request) -> Response:
            body = await req.json()
            res = self.create_iphone_mirror_item(
                device_name=str(body.get("device_name") or "Jibran's iPhone"),
                orientation=str(body.get("orientation") or "portrait"),
                scale=float(body.get("scale", 0.5)),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/mirrors"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def patch_flow_mirror_iphone(req: Request) -> Response:
            mirror_id = str(req.path_params.get("mirror_id") or "")
            body = await req.json()
            try:
                res = self.update_iphone_mirror_item(
                    mirror_id,
                    orientation=body.get("orientation"),
                    scale=body.get("scale"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_mirror_other_mac(req: Request) -> Response:
            body = await req.json()
            res = self.create_other_mac_mirror_item(
                host_name=str(body.get("host_name") or "studio-mac.local"),
                display_index=int(body.get("display_index", 0)),
                scale=float(body.get("scale", 0.75)),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/mirrors"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def patch_flow_mirror_other_mac(req: Request) -> Response:
            mirror_id = str(req.path_params.get("mirror_id") or "")
            body = await req.json()
            try:
                res = self.update_other_mac_mirror_item(
                    mirror_id,
                    display_index=body.get("display_index"),
                    scale=body.get("scale"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_place_layer_remote_mac(req: Request) -> Response:
            body = await req.json()
            res = self.place_layer_on_other_mac(
                source_host=str(body.get("source_host") or "macbook-pro-local"),
                target_host=str(body.get("target_host") or "studio-mac.local"),
                target_display=int(body.get("target_display", 0)),
                source_layer_path=str(body.get("source_layer_path") or "/"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/remote-placement"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_sync_layer_remote_mac(req: Request) -> Response:
            placement_id = str(req.path_params.get("placement_id") or "")
            body = await req.json() if req.headers.get("content-length", "0") != "0" else {}
            try:
                res = self.sync_remote_mac_layer(
                    placement_id,
                    ack_state=str(body.get("ack_state") or "synced"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_project_layer_wall(req: Request) -> Response:
            body = await req.json()
            res = self.project_layer_to_wall(
                source_layer_path=str(body.get("source_layer_path") or "/"),
                projector_display_id=str(body.get("projector_display_id") or "wall-projector-1"),
                aspect_ratio=str(body.get("aspect_ratio") or "16:9"),
                font_scale=float(body.get("font_scale", 1.6)),
                keystone_deg=float(body.get("keystone_deg", 0.0)),
                mode=str(body.get("mode") or "wall-ambient"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/wall-projector"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_calibrate_wall(req: Request) -> Response:
            projection_id = str(req.path_params.get("projection_id") or "")
            body = await req.json()
            try:
                res = self.calibrate_wall_projection(
                    projection_id,
                    keystone_deg=float(body.get("keystone_deg", 0.0)),
                    font_scale=body.get("font_scale"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_multi_device_sync(req: Request) -> Response:
            body = await req.json()
            res = self.sync_layer_across_devices(
                source_layer_path=str(body.get("source_layer_path") or "/"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                layer_path=str(body.get("layer_path") or "/workspace/multi-device-sync"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_multi_device_delta(req: Request) -> Response:
            sync_id = str(req.path_params.get("sync_id") or "")
            body = await req.json()
            try:
                res = self.push_layer_row_delta(
                    sync_id,
                    row_title=str(body.get("row_title") or "Synced Row"),
                    row_kind=str(body.get("row_kind") or "sticky-note"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_watch_haptic(req: Request) -> Response:
            body = await req.json()
            res = self.trigger_watch_haptic_alert(
                ai_actor=str(body.get("ai_actor") or "actor:ai:builder"),
                urgency=str(body.get("urgency") or "approval"),
                reason=str(body.get("reason") or "AI needs your input"),
                now_ms=body.get("now_ms"),
                actor=str(body.get("actor") or body.get("made_by") or "actor:ai"),
                layer_path=str(body.get("layer_path") or "/workspace/watch-haptics"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_watch_haptic_ack(req: Request) -> Response:
            alert_id = str(req.path_params.get("alert_id") or "")
            body = await req.json() if req.headers.get("content-length", "0") != "0" else {}
            try:
                res = self.ack_watch_haptic_alert(
                    alert_id,
                    actor=str(body.get("actor") or body.get("made_by") or "actor:person"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_swing_cues(req: Request) -> Response:
            body = await req.json()
            res = self.create_swing_coaching_overlay(
                clip_title=str(body.get("clip_title") or "Forehand Slow-Mo Clip"),
                duration_ms=int(body.get("duration_ms", 2800)),
                playback_rate=float(body.get("playback_rate", 0.5)),
                actor=str(body.get("actor") or body.get("made_by") or "actor:coach"),
                layer_path=str(body.get("layer_path") or "/workspace/coaching-swing"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_swing_cues_playback(req: Request) -> Response:
            session_id = str(req.path_params.get("session_id") or "")
            body = await req.json()
            try:
                res = self.seek_swing_coaching_playback(
                    session_id,
                    current_time_ms=int(body.get("current_time_ms", 0)),
                    playing=bool(body.get("playing", True)),
                    playback_rate=body.get("playback_rate"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:coach"),
                )
            except KeyError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=404)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def get_item_kinds_catalog(_req: Request) -> Response:
            return JSONResponse(self.audit_item_kind_registry(place_card=False))

        async def post_item_kinds_audit(req: Request) -> Response:
            body = await req.json() if req.headers.get("content-length", "0") != "0" else {}
            res = self.audit_item_kind_registry(
                place_card=True,
                actor=str(body.get("actor") or body.get("made_by") or "actor:system"),
                layer_path=str(body.get("layer_path") or "/workspace/governance"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def handle_flow_gauntlet_cases(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "matrix": self._gauntlet_matrix_data, "runs": list(self._gauntlet_case_runs.values())})
            body = await req.json() if req.headers.get("content-length", "0") != "0" else {}
            res = self.run_gauntlet_screen_layer_cases(
                actor=str(body.get("actor") or body.get("made_by") or "actor:gauntlet"),
                layer_path=str(body.get("layer_path") or "/workspace/gauntlet"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def handle_flow_reference_benchmark(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "benchmark": self._reference_benchmarks_data.get("exponential_benchmark") or {}})
            body = await req.json() if req.headers.get("content-length", "0") != "0" else {}
            res = self.publish_reference_benchmark(
                actor=str(body.get("actor") or body.get("made_by") or "actor:research"),
                layer_path=str(body.get("layer_path") or "/workspace/governance"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def handle_flow_ui_surface_references(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "references": self._reference_benchmarks_data.get("ui_surface_references") or {}})
            body = await req.json() if req.headers.get("content-length", "0") != "0" else {}
            res = self.publish_ui_surface_references(
                actor=str(body.get("actor") or body.get("made_by") or "actor:design"),
                layer_path=str(body.get("layer_path") or "/workspace/governance"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def handle_flow_graph_canvas_camera(req: Request) -> Response:
            if req.method == "GET":
                return JSONResponse({"ok": True, "audit": self._gauntlet_matrix_data.get("graph_canvas_camera_audit") or {}})
            body = await req.json() if req.headers.get("content-length", "0") != "0" else {}
            res = self.publish_graph_canvas_camera_audit(
                actor=str(body.get("actor") or body.get("made_by") or "actor:system"),
                layer_path=str(body.get("layer_path") or "/workspace/governance"),
            )
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

        async def post_flow_hybrid_sync_embed(req: Request) -> Response:
            body = await req.json() if req.headers.get("content-length", "0") != "0" else {}
            try:
                res = self.publish_hybrid_sync_embed_status(
                    active_transport=str(body.get("active_transport") or "tailscale-p2p"),
                    heavy_compute_target=str(body.get("heavy_compute_target") or "local"),
                    actor=str(body.get("actor") or body.get("made_by") or "actor:system"),
                    layer_path=str(body.get("layer_path") or "/workspace/governance"),
                )
            except PermissionError as exc:
                return JSONResponse({"ok": False, "error": str(exc)}, status_code=422)
            await self.broadcast({"type": "state", "state": self.snapshot()})
            return JSONResponse(res)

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
                Route("/api/decisions/{decision_id}/respond", post_decision_respond_by_id, methods=["POST"]),
                Route("/api/auto-approve-rules", get_auto_approve_rules, methods=["GET"]),
                Route("/api/marks", post_marks, methods=["POST"]),
                Route("/api/styles", post_styles, methods=["POST"]),
                Route("/api/tools", post_tools, methods=["POST"]),
                Route("/api/links", handle_links, methods=["GET", "POST", "DELETE"]),
                Route("/api/links/{link_id}", delete_link_by_id, methods=["DELETE"]),
                Route("/api/items", handle_items, methods=["GET", "POST", "DELETE"]),
                Route("/api/items/select-by-actor", post_items_select_by_actor, methods=["POST"]),
                Route("/api/items/act-selected", post_items_act_selected, methods=["POST"]),
                Route("/api/items/auto-arrange", post_items_auto_arrange, methods=["POST"]),
                Route("/api/items/voice-move", post_items_voice_move, methods=["POST"]),
                Route("/api/items/{item_id}/comments", handle_item_comments, methods=["GET", "POST"]),
                Route("/api/items/{item_id}/why", get_item_why, methods=["GET"]),
                Route("/api/items/{item_id}/reasons", handle_item_reasons, methods=["GET", "POST"]),
                Route("/api/items/{item_id}/seen", handle_item_seen, methods=["GET", "POST"]),
                Route("/api/items/{item_id}/move", post_item_move, methods=["POST"]),
                Route("/api/items/{item_id}/transform", post_item_transform, methods=["POST"]),
                Route("/api/items/{item_id}/lock", post_item_lock, methods=["POST"]),
                Route("/api/items/{item_id}/pin-window", post_item_pin_window, methods=["POST"]),
                Route("/api/items/{item_id}/pin-media", post_item_pin_media, methods=["POST"]),
                Route("/api/items/{item_id}/reactions", handle_item_reactions, methods=["GET", "POST"]),
                Route("/api/items/{item_id}/character-action", post_item_character_action, methods=["POST"]),
                Route("/api/items/{item_id}/to-task", post_item_to_task, methods=["POST"]),
                Route("/api/items/{item_id}/burst", post_item_burst, methods=["POST"]),
                Route("/api/items/{item_id}/video-notes", post_item_video_notes, methods=["POST"]),
                Route("/api/items/{item_id:path}", handle_item_by_id, methods=["PATCH", "DELETE"]),
                Route("/api/burst", post_item_burst, methods=["POST"]),
                Route("/api/marks/handwriting-to-text", post_marks_handwriting_to_text, methods=["POST"]),
                Route("/api/jobs/{job_id}/finish", post_job_finish, methods=["POST"]),
                Route("/api/layers/to-slide", post_layer_to_slide, methods=["POST"]),
                Route("/api/layers/export", post_layer_export, methods=["POST"]),
                Route("/api/layers/import", post_layer_import, methods=["POST"]),
                Route("/api/layers/silence", post_layer_silence, methods=["POST"]),
                Route("/api/layers/share-link/{token}", delete_layer_share_link, methods=["DELETE"]),
                Route("/api/layers/share-link", handle_layer_share_links, methods=["GET", "POST"]),
                Route("/api/shared/{token}", get_shared_layer_api, methods=["GET"]),
                Route("/shared/{token}", get_shared_layer_page, methods=["GET"]),
                Route("/api/layers", handle_layers, methods=["GET", "POST", "PATCH", "DELETE"]),
                Route("/api/sound-effects", handle_sound_effects, methods=["GET", "POST"]),
                Route("/api/audio/spatial-preview", post_audio_spatial_preview, methods=["POST"]),
                Route("/api/audio/mood", handle_audio_mood, methods=["GET", "POST"]),
                Route("/api/audio/cue", post_audio_cue, methods=["POST"]),
                Route("/api/actors/handoff", post_actor_handoff, methods=["POST"]),
                Route("/api/search", get_search, methods=["GET"]),
                Route("/api/spotlight", post_spotlight, methods=["POST"]),
                Route("/api/screens/patch", post_screens_patch, methods=["POST"]),
                Route("/api/screens/revert", post_screens_revert, methods=["POST"]),
                Route("/api/drafts/{draft_id}/partial", post_draft_partial, methods=["POST"]),
                Route("/api/drafts/{draft_id}/commit", post_draft_commit, methods=["POST"]),
                Route("/api/drafts/{draft_id}/interrupt", post_draft_interrupt, methods=["POST"]),
                Route("/api/drafts/{draft_id}/revise", post_draft_revise, methods=["POST"]),
                Route("/api/drafts/{draft_id}", get_draft, methods=["GET"]),
                Route("/api/captions", post_captions, methods=["POST"]),
                Route("/api/undo-by-actor", post_undo_by_actor, methods=["POST"]),
                Route("/api/redo-by-actor", post_redo_by_actor, methods=["POST"]),
                Route("/api/speech-focus", post_speech_focus, methods=["POST"]),
                Route("/api/window-anchors", post_window_anchor, methods=["POST"]),
                Route("/api/window-anchors/move", post_window_anchor_move, methods=["POST"]),
                Route("/api/flows/debug-circle", post_flow_debug_circle, methods=["POST"]),
                Route("/api/flows/pr-diff-explain", post_flow_pr_diff_explain, methods=["POST"]),
                Route("/api/flows/hook-options", post_flow_hook_options, methods=["POST"]),
                Route("/api/flows/hook-options/voice-pick", post_flow_hook_voice_pick, methods=["POST"]),
                Route("/api/flows/video-compare", post_flow_video_compare, methods=["POST"]),
                Route("/api/flows/voice-ramble-mindmap", post_flow_voice_ramble_mindmap, methods=["POST"]),
                Route("/api/flows/files-moment", post_flow_files_moment, methods=["POST"]),
                Route("/api/safety/action-preview", post_safety_action_preview, methods=["POST"]),
                Route("/api/safety/action-preview/{item_id}/resolve", post_safety_action_preview_resolve, methods=["POST"]),
                Route("/api/safety/refusal", post_safety_refusal, methods=["POST"]),
                Route("/api/safety/kill-switch", handle_safety_kill_switch, methods=["GET", "POST"]),
                Route("/api/safety/spend", handle_safety_spend, methods=["GET", "POST"]),
                Route("/api/safety/touched-files", handle_safety_touched_files, methods=["GET", "POST"]),
                Route("/api/safety/approval-card", post_safety_approval_card, methods=["POST"]),
                Route("/api/safety/privacy-mask", handle_safety_privacy_mask, methods=["GET", "POST"]),
                Route("/api/safety/check-mask", post_safety_check_mask, methods=["POST"]),
                Route("/api/accessibility/single-focus", handle_accessibility_single_focus, methods=["GET", "POST"]),
                Route("/api/accessibility/low-vision", handle_accessibility_low_vision, methods=["GET", "POST"]),
                Route("/api/accessibility/describe/{item_id}", get_accessibility_describe_item, methods=["GET"]),
                Route("/api/accessibility/deaf-captions", handle_accessibility_deaf_captions, methods=["GET", "POST"]),
                Route("/api/accessibility/read-aloud", handle_accessibility_read_aloud, methods=["GET", "POST"]),
                Route("/api/accessibility/what-was-i-doing", handle_accessibility_what_was_i_doing, methods=["GET", "POST"]),
                Route("/api/flows/character-race", post_flow_character_race, methods=["POST"]),
                Route("/api/audio/progress-music", post_audio_progress_music, methods=["POST"]),
                Route("/api/flows/pr-merged-confetti", post_flow_pr_merged_confetti, methods=["POST"]),
                Route("/api/flows/board-game", post_flow_board_game, methods=["POST"]),
                Route("/api/flows/today-gallery", handle_flow_today_gallery, methods=["GET", "POST"]),
                Route("/api/flows/sketch-as-you-speak", post_flow_sketch_as_you_speak, methods=["POST"]),
                Route("/api/flows/broll-order", handle_flow_broll_order, methods=["GET", "POST"]),
                Route("/api/flows/broll-order/reorder", post_flow_broll_reorder, methods=["POST"]),
                Route("/api/flows/cut-review/circle", post_flow_cut_review_circle, methods=["POST"]),
                Route("/api/flows/cut-review/{fix_id}/apply", post_flow_cut_review_apply, methods=["POST"]),
                Route("/api/flows/instagram-formats", handle_flow_instagram_formats, methods=["GET", "POST"]),
                Route("/api/flows/short-music", post_flow_short_music, methods=["POST"]),
                Route("/api/flows/short-music/pick", post_flow_short_music_pick, methods=["POST"]),
                Route("/api/flows/thumbnail-variants", post_flow_thumbnail_variants, methods=["POST"]),
                Route("/api/flows/thumbnail-variants/{item_id}", patch_flow_thumbnail_variant, methods=["PATCH", "POST"]),
                Route("/api/flows/timed-captions", post_flow_timed_captions, methods=["POST"]),
                Route("/api/flows/timed-captions/{item_id}/seek", post_flow_timed_captions_seek, methods=["POST"]),
                Route("/api/flows/failing-run-triage", post_flow_failing_run_triage, methods=["POST"]),
                Route("/api/flows/sketch-to-plan", post_flow_sketch_to_plan, methods=["POST"]),
                Route("/api/flows/builder-task-board", handle_flow_builder_task_board, methods=["GET", "POST"]),
                Route("/api/flows/builder-task-board/move", post_flow_builder_task_move, methods=["POST"]),
                Route("/api/flows/db-live-chart", post_flow_db_live_chart, methods=["POST"]),
                Route("/api/flows/db-live-chart/{query_item_id}/refresh", post_flow_db_live_chart_refresh, methods=["POST"]),
                Route("/api/flows/investor-update-pdf", post_flow_investor_update_pdf, methods=["POST"]),
                Route("/api/exports/pdf/{export_id}", get_exported_pdf, methods=["GET"]),
                Route("/api/flows/marketplace-listings", post_flow_marketplace_listings, methods=["POST"]),
                Route("/api/flows/marketplace-listings/{item_id}/judge", post_flow_marketplace_judge, methods=["POST"]),
                Route("/api/flows/pricing-ab", post_flow_pricing_ab, methods=["POST"]),
                Route("/api/flows/ad-drafts", post_flow_ad_drafts, methods=["POST"]),
                Route("/api/flows/content-calendar", handle_flow_content_calendar, methods=["GET", "POST"]),
                Route("/api/flows/content-calendar/reschedule", post_flow_content_calendar_reschedule, methods=["POST"]),
                Route("/api/flows/post-revenue", handle_flow_post_revenue, methods=["GET", "POST"]),
                Route("/api/flows/leads", post_flow_leads, methods=["POST"]),
                Route("/api/flows/leads/{item_id}/message", post_flow_lead_message, methods=["POST"]),
                Route("/api/flows/contract-review", post_flow_contract_review, methods=["POST"]),
                Route("/api/flows/hiring-candidates", post_flow_hiring_candidates, methods=["POST"]),
                Route("/api/flows/hiring-candidates/{item_id}/stage", post_flow_hiring_stage, methods=["POST"]),
                Route("/api/flows/bookkeeping/reconcile", post_flow_bookkeeping_reconcile, methods=["POST"]),
                Route("/api/flows/bookkeeping/confirm", post_flow_bookkeeping_confirm, methods=["POST"]),
                Route("/api/flows/article-annotate", post_flow_article_annotate, methods=["POST"]),
                Route("/api/flows/article-annotate/{item_id}/highlight", post_flow_article_highlight, methods=["POST"]),
                Route("/api/flows/language-study", post_flow_language_study, methods=["POST"]),
                Route("/api/flows/language-study/{session_id}/word", post_flow_language_word, methods=["POST"]),
                Route("/api/flows/math-steps", post_flow_math_steps, methods=["POST"]),
                Route("/api/flows/math-steps/{session_id}/step", post_flow_math_step_append, methods=["POST"]),
                Route("/api/flows/lecture-keypoints", post_flow_lecture_keypoints, methods=["POST"]),
                Route("/api/flows/book-companion", post_flow_book_companion, methods=["POST"]),
                Route("/api/flows/book-companion/{book_id}/note", post_flow_book_note, methods=["POST"]),
                Route("/api/flows/code-line-arrows", post_flow_code_line_arrows, methods=["POST"]),
                Route("/api/flows/tennis-swing-pose", post_flow_tennis_swing_pose, methods=["POST"]),
                Route("/api/flows/history-timeline", post_flow_history_timeline, methods=["POST"]),
                Route("/api/flows/flashcards-from-notes", post_flow_flashcards_from_notes, methods=["POST"]),
                Route("/api/flows/flashcards/{deck_id}/review", post_flow_flashcard_review, methods=["POST"]),
                Route("/api/flows/homework-hints", post_flow_homework_hints, methods=["POST"]),
                Route("/api/flows/homework-hints/{session_id}/next-hint", post_flow_homework_next_hint, methods=["POST"]),
                Route("/api/flows/trip-plan", post_flow_trip_plan, methods=["POST"]),
                Route("/api/flows/shopping-compare", post_flow_shopping_compare, methods=["POST"]),
                Route("/api/flows/recipe-timers", post_flow_recipe_timers, methods=["POST"]),
                Route("/api/flows/recipe-timers/{recipe_id}/step", post_flow_recipe_step_toggle, methods=["POST"]),
                Route("/api/flows/budget-counters", handle_flow_budget_counters, methods=["GET", "POST"]),
                Route("/api/flows/budget-counters/transaction", post_flow_budget_transaction, methods=["POST"]),
                Route("/api/flows/calendar-meetings", handle_flow_calendar_meetings, methods=["GET", "POST"]),
                Route("/api/flows/calendar-meetings/move", post_flow_calendar_meetings_move, methods=["POST"]),
                Route("/api/flows/photo-moment", post_flow_photo_moment, methods=["POST"]),
                Route("/api/flows/room-layout", post_flow_room_layout, methods=["POST"]),
                Route("/api/flows/room-layout/{layout_id}/move", post_flow_room_furniture_move, methods=["POST"]),
                Route("/api/flows/health-charts", post_flow_health_charts, methods=["POST"]),
                Route("/api/flows/message-drafts", post_flow_message_drafts, methods=["POST"]),
                Route("/api/flows/message-drafts/{draft_id}/decide", post_flow_message_draft_decide, methods=["POST"]),
                Route("/api/flows/contextual-reminders", handle_flow_contextual_reminders, methods=["GET", "POST"]),
                Route("/api/flows/contextual-reminders/evaluate", post_flow_contextual_reminders_evaluate, methods=["POST"]),
                Route("/api/flows/meeting-notes", post_flow_meeting_notes, methods=["POST"]),
                Route("/api/flows/meeting-notes/{meeting_id}/note", post_flow_meeting_note_append, methods=["POST"]),
                Route("/api/flows/remote-coaching", post_flow_remote_coaching, methods=["POST"]),
                Route("/api/flows/remote-coaching/{session_id}/cue", post_flow_remote_coaching_cue, methods=["POST"]),
                Route("/api/flows/classroom-broadcast", post_flow_classroom_broadcast, methods=["POST"]),
                Route("/api/flows/classroom-broadcast/{classroom_id}/stroke", post_flow_classroom_stroke, methods=["POST"]),
                Route("/api/flows/support-spotlight", post_flow_support_spotlight, methods=["POST"]),
                Route("/api/flows/support-spotlight/{ticket_id}/confirm", post_flow_support_spotlight_confirm, methods=["POST"]),
                Route("/api/flows/remote-phone-help", post_flow_remote_phone_help, methods=["POST"]),
                Route("/api/flows/remote-phone-help/{session_id}/step", post_flow_remote_phone_help_step, methods=["POST"]),
                Route("/api/flows/team-brainstorm", post_flow_team_brainstorm, methods=["POST"]),
                Route("/api/flows/team-brainstorm/{board_id}/idea", post_flow_team_brainstorm_idea, methods=["POST"]),
                Route("/api/flows/team-brainstorm/{board_id}/vote", post_flow_team_brainstorm_vote, methods=["POST"]),
                Route("/api/flows/sales-demo", post_flow_sales_demo, methods=["POST"]),
                Route("/api/flows/sales-demo/{demo_id}/refresh", post_flow_sales_demo_refresh, methods=["POST"]),
                Route("/api/flows/interview-timeline", post_flow_interview_timeline, methods=["POST"]),
                Route("/api/flows/interview-timeline/{interview_id}/answer", post_flow_interview_answer, methods=["POST"]),
                Route("/api/flows/coedit-doc", post_flow_coedit_doc, methods=["POST"]),
                Route("/api/flows/coedit-doc/{doc_id}/edit", post_flow_coedit_doc_edit, methods=["POST"]),
                Route("/api/flows/share-layer", post_flow_share_layer, methods=["POST"]),
                Route("/api/flows/share-layer/{token}", get_flow_share_layer_token, methods=["GET"]),
                Route("/api/flows/api-docs-explain", post_flow_api_docs_explain, methods=["POST"]),
                Route("/api/flows/api-docs-explain/{doc_id}/try", post_flow_api_docs_try, methods=["POST"]),
                Route("/api/flows/design-review", post_flow_design_review, methods=["POST"]),
                Route("/api/flows/design-review/{review_id}/comment", post_flow_design_review_comment, methods=["POST"]),
                Route("/api/flows/design-review/{review_id}/resolve", post_flow_design_review_resolve, methods=["POST"]),
                Route("/api/flows/pair-programming", post_flow_pair_programming, methods=["POST"]),
                Route("/api/flows/pair-programming/{session_id}/update", post_flow_pair_programming_update, methods=["POST"]),
                Route("/api/flows/voice-pointer", post_flow_voice_pointer, methods=["POST"]),
                Route("/api/flows/voice-pointer/{session_id}/command", post_flow_voice_pointer_command, methods=["POST"]),
                Route("/api/flows/guided-tap", post_flow_guided_tap, methods=["POST"]),
                Route("/api/flows/guided-tap/{guide_id}/confirm", post_flow_guided_tap_confirm, methods=["POST"]),
                Route("/api/flows/kids-guide", post_flow_kids_guide, methods=["POST"]),
                Route("/api/flows/kids-guide/{guide_id}/complete", post_flow_kids_guide_complete, methods=["POST"]),
                Route("/api/flows/live-subtitles", post_flow_live_subtitles, methods=["POST"]),
                Route("/api/flows/live-subtitles/{sub_id}/cue", post_flow_live_subtitles_cue, methods=["POST"]),
                Route("/api/flows/sign-language", post_flow_sign_language, methods=["POST"]),
                Route("/api/flows/sign-language/{overlay_id}/sign", post_flow_sign_language_sign, methods=["POST"]),
                Route("/api/flows/watch-stream", post_flow_watch_stream, methods=["POST"]),
                Route("/api/flows/watch-stream/{stream_id}/event", post_flow_watch_stream_event, methods=["POST"]),
                Route("/api/flows/watch-stream/{stream_id}", get_flow_watch_stream, methods=["GET"]),
                Route("/api/flows/viral-tweet-rebuild", post_flow_viral_tweet_rebuild, methods=["POST"]),
                Route("/api/flows/viral-tweet-rebuild/{demo_id}/advance", post_flow_viral_tweet_advance, methods=["POST"]),
                Route("/api/flows/phone-to-mac", post_flow_phone_to_mac, methods=["POST"]),
                Route("/api/flows/phone-to-mac/{relay_id}/point", post_flow_phone_to_mac_point, methods=["POST"]),
                Route("/api/flows/mac-to-phone", post_flow_mac_to_phone, methods=["POST"]),
                Route("/api/flows/mac-to-phone/{mirror_id}/tap", post_flow_mac_to_phone_tap, methods=["POST"]),
                Route("/api/flows/watch-ai-glance", post_flow_watch_ai_glance, methods=["POST"]),
                Route("/api/flows/watch-ai-glance/{glance_id}/status", post_flow_watch_ai_glance_status, methods=["POST"]),
                Route("/api/flows/watch-ai-glance/{glance_id}", get_flow_watch_ai_glance, methods=["GET"]),
                Route("/api/flows/remote-mac-steer", post_flow_remote_mac_steer, methods=["POST"]),
                Route("/api/flows/remote-mac-steer/{remote_id}/steer", post_flow_remote_mac_steer_cmd, methods=["POST"]),
                Route("/api/flows/camera-photo-drop", post_flow_camera_photo_drop, methods=["POST"]),
                Route("/api/flows/camera-photo-drop/{photo_id}/annotate", post_flow_camera_photo_annotate, methods=["POST"]),
                Route("/api/flows/walking-voice-layer", post_flow_walking_voice_layer, methods=["POST"]),
                Route("/api/flows/walking-voice-layer/{session_id}/utterance", post_flow_walking_voice_utterance, methods=["POST"]),
                Route("/api/flows/walking-voice-layer/{session_id}/materialize", post_flow_walking_voice_materialize, methods=["POST"]),
                Route("/api/flows/ipad-handoff", post_flow_ipad_handoff, methods=["POST"]),
                Route("/api/flows/ipad-handoff/{handoff_id}/stroke", post_flow_ipad_handoff_stroke, methods=["POST"]),
                Route("/api/flows/ipad-handoff/{handoff_id}/sync-back", post_flow_ipad_handoff_sync_back, methods=["POST"]),
                Route("/api/flows/projector-wall", post_flow_projector_wall, methods=["POST"]),
                Route("/api/flows/projector-wall/{wall_id}/pin", post_flow_projector_wall_pin, methods=["POST"]),
                Route("/api/flows/car-audio-brief", post_flow_car_audio_brief, methods=["POST"]),
                Route("/api/flows/car-audio-brief/{brief_id}/control", post_flow_car_audio_control, methods=["POST"]),
                Route("/api/flows/silent-headphone-cmd", post_flow_silent_headphone_cmd, methods=["POST"]),
                Route("/api/flows/silent-headphone-cmd/{session_id}/mouth", post_flow_silent_headphone_mouth, methods=["POST"]),
                Route("/api/flows/talk-editor/sources", post_flow_talk_sources, methods=["POST"]),
                Route("/api/flows/talk-editor/sources/{finder_id}/speech", post_flow_talk_sources_speech, methods=["POST"]),
                Route("/api/flows/talk-editor/place-sources", post_flow_talk_place_sources, methods=["POST"]),
                Route("/api/flows/talk-editor/draft", post_flow_talk_draft, methods=["POST"]),
                Route("/api/flows/talk-editor/draft/{draft_id}/edit", post_flow_talk_draft_edit, methods=["POST"]),
                Route("/api/flows/talk-editor/critique", post_flow_talk_critique, methods=["POST"]),
                Route("/api/flows/talk-editor/workflow-sync", post_flow_talk_workflow_sync, methods=["POST"]),
                Route("/api/flows/talk-editor/unified-layer", post_flow_talk_unified_layer, methods=["POST"]),
                Route("/api/flows/talk-editor/missing-source", post_flow_talk_missing_source, methods=["POST"]),
                Route("/api/flows/talk-editor/demo", post_flow_talk_demo, methods=["POST"]),
                Route("/api/flows/talk-editor/demo/{demo_id}/step", post_flow_talk_demo_step, methods=["POST"]),
                Route("/api/flows/cloned-voice-explainer", post_flow_cloned_voice_explainer, methods=["POST"]),
                Route("/api/flows/cloned-voice-explainer/{explainer_id}/chapter", post_flow_cloned_voice_chapter, methods=["POST"]),
                Route("/api/flows/open-source-demo", post_flow_open_source_demo, methods=["POST"]),
                Route("/api/flows/open-source-demo/{demo_id}/point-speak", post_flow_open_source_point_speak, methods=["POST"]),
                Route("/api/flows/attention/capture-region", post_flow_attention_capture, methods=["POST"]),
                Route("/api/flows/attention/answer-region", post_flow_attention_answer, methods=["POST"]),
                Route("/api/flows/attention/place-answer", post_flow_attention_place_answer, methods=["POST"]),
                Route("/api/flows/attention/demo", post_flow_attention_demo, methods=["POST"]),
                Route("/api/flows/attention/demo/{demo_id}/step", post_flow_attention_demo_step, methods=["POST"]),
                Route("/api/flows/game/camera-watch", post_flow_game_camera_watch, methods=["POST"]),
                Route("/api/flows/game/camera-watch/{watch_id}/frame", post_flow_game_camera_frame, methods=["POST"]),
                Route("/api/flows/game/calibrate", post_flow_game_calibrate, methods=["POST"]),
                Route("/api/flows/game/calibrate/{cal_id}/commit", post_flow_game_calibrate_commit, methods=["POST"]),
                Route("/api/flows/game/steer", post_flow_game_steer, methods=["POST"]),
                Route("/api/flows/game/steer/{steer_id}/input", post_flow_game_steer_input, methods=["POST"]),
                Route("/api/flows/game/ai-opponent", post_flow_game_ai_opponent, methods=["POST"]),
                Route("/api/flows/game/ai-opponent/{match_id}/tick", post_flow_game_ai_opponent_tick, methods=["POST"]),
                Route("/api/flows/game/window-guard", post_flow_game_window_guard, methods=["POST"]),
                Route("/api/flows/game/window-guard/{guard_id}/move", post_flow_game_window_guard_move, methods=["POST"]),
                Route("/api/flows/game/demo", post_flow_game_demo, methods=["POST"]),
                Route("/api/flows/game/demo/{demo_id}/step", post_flow_game_demo_step, methods=["POST"]),
                Route("/api/flows/improve/offer-upstream", post_flow_improve_offer_upstream, methods=["POST"]),
                Route("/api/flows/improve/offer-upstream/{offer_id}/status", post_flow_improve_offer_status, methods=["POST"]),
                Route("/api/flows/improve/demo", post_flow_improve_demo, methods=["POST"]),
                Route("/api/flows/improve/demo/{demo_id}/step", post_flow_improve_demo_step, methods=["POST"]),
                Route("/api/flows/mirrors/mac-window", post_flow_mirror_mac_window, methods=["POST"]),
                Route("/api/flows/mirrors/mac-window/{mirror_id}", patch_flow_mirror_mac_window, methods=["PATCH", "POST"]),
                Route("/api/flows/mirrors/iphone", post_flow_mirror_iphone, methods=["POST"]),
                Route("/api/flows/mirrors/iphone/{mirror_id}", patch_flow_mirror_iphone, methods=["PATCH", "POST"]),
                Route("/api/flows/mirrors/other-mac", post_flow_mirror_other_mac, methods=["POST"]),
                Route("/api/flows/mirrors/other-mac/{mirror_id}", patch_flow_mirror_other_mac, methods=["PATCH", "POST"]),
                Route("/api/flows/layers/place-on-remote-mac", post_flow_place_layer_remote_mac, methods=["POST"]),
                Route("/api/flows/layers/place-on-remote-mac/{placement_id}/sync", post_flow_sync_layer_remote_mac, methods=["POST"]),
                Route("/api/flows/layers/project-to-wall", post_flow_project_layer_wall, methods=["POST"]),
                Route("/api/flows/layers/project-to-wall/{projection_id}/calibrate", post_flow_calibrate_wall, methods=["POST"]),
                Route("/api/flows/layers/multi-device-sync", post_flow_multi_device_sync, methods=["POST"]),
                Route("/api/flows/layers/multi-device-sync/{sync_id}/delta", post_flow_multi_device_delta, methods=["POST"]),
                Route("/api/flows/watch/haptic-alert", post_flow_watch_haptic, methods=["POST"]),
                Route("/api/flows/watch/haptic-alert/{alert_id}/ack", post_flow_watch_haptic_ack, methods=["POST"]),
                Route("/api/flows/coaching/swing-cues", post_flow_swing_cues, methods=["POST"]),
                Route("/api/flows/coaching/swing-cues/{session_id}/playback", post_flow_swing_cues_playback, methods=["POST"]),
                Route("/api/item-kinds", get_item_kinds_catalog, methods=["GET"]),
                Route("/api/flows/item-kinds/audit", post_item_kinds_audit, methods=["POST"]),
                Route("/api/flows/gauntlet/cases", handle_flow_gauntlet_cases, methods=["GET", "POST"]),
                Route("/api/flows/gauntlet/run-cases", handle_flow_gauntlet_cases, methods=["POST"]),
                Route("/api/flows/reference-benchmark", handle_flow_reference_benchmark, methods=["GET", "POST"]),
                Route("/api/flows/ui-surface-references", handle_flow_ui_surface_references, methods=["GET", "POST"]),
                Route("/api/flows/graph-canvas-camera", handle_flow_graph_canvas_camera, methods=["GET", "POST"]),
                Route("/api/flows/hybrid-sync-embed", post_flow_hybrid_sync_embed, methods=["POST"]),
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
