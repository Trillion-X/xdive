"""Append-only board & placed-item store for Python runtimes.

Replaces ad-hoc text-only placed items with canonical board items carrying:
``id``, ``kind``, ``renderer_owner``, ``renderer``, ``layer_path``, ``made_by``,
``x``, ``y``, ``width``, ``height``, ``title``, ``data``, ``selected``, ``z_index``.

Reads open DATA item-kind descriptors from ``../read-data/item-kinds.json`` (zero
hardcoded ``if kind == ...`` switches; unknown kinds fall back to ``link-card``).
"""

from __future__ import annotations

import copy
import json
import math
import re
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

ITEM_KINDS_PATH = Path(__file__).resolve().parent.parent / "read-data" / "item-kinds.json"
AUDIO_PROFILES_PATH = Path(__file__).resolve().parent.parent / "read-data" / "audio-profiles.json"
SKETCH_SHAPES_PATH = Path(__file__).resolve().parent.parent / "read-data" / "sketch-shapes.json"


def load_audio_profiles(path: Path = AUDIO_PROFILES_PATH) -> Dict[str, Any]:
    with path.open("r", encoding="utf-8") as fh:
        return json.load(fh)


def load_sketch_shapes(path: Path = SKETCH_SHAPES_PATH) -> Dict[str, Any]:
    with path.open("r", encoding="utf-8") as fh:
        return json.load(fh)


def resolve_progress_music_tier(
    progress_ratio: float,
    profiles: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    """Resolve open-DATA rising music parameters for a 0..1 work completion ratio (`ledger:use:092`)."""
    prof = profiles if profiles is not None else load_audio_profiles()
    curve = prof.get("progress_music_curve") or []
    clamped = max(0.0, min(1.0, float(progress_ratio)))
    chosen: Dict[str, Any] = {
        "min_progress": 0.0,
        "stage": "starting",
        "mood": "calm",
        "bpm": 66,
        "energy": 0.2,
        "active_stems": ["pad"],
        "musical_key": "F major",
    }
    for tier in sorted(curve, key=lambda t: float(t.get("min_progress", 0.0))):
        if clamped + 1e-9 >= float(tier.get("min_progress", 0.0)):
            chosen = copy.deepcopy(tier)
    # Smoothly interpolate BPM slightly inside the stage for responsive feel
    base_bpm = int(chosen.get("bpm", 80))
    bpm = int(round(base_bpm + clamped * 6)) if clamped < 1.0 else base_bpm
    energy = round(max(float(chosen.get("energy", 0.2)), clamped), 3)
    waveform = [round(max(0.15, min(1.0, 0.2 + energy * (0.4 + 0.4 * ((i * 7 + 3) % 5) / 4.0))), 2) for i in range(12)]
    return {
        "progress": round(clamped, 4),
        "stage": str(chosen.get("stage") or "starting"),
        "mood": str(chosen.get("mood") or "calm"),
        "bpm": bpm,
        "energy": energy,
        "active_stems": list(chosen.get("active_stems") or ["pad"]),
        "musical_key": str(chosen.get("musical_key") or "F major"),
        "waveform": waveform,
    }


def build_sketch_strokes(
    utterance: str,
    *,
    x: float = 120.0,
    y: float = 120.0,
    width: float = 320.0,
    height: float = 240.0,
    shapes_data: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    """Resolve spoken sketch utterance into real canvas & SVG strokes from open-DATA `sketch-shapes.json` (`ledger:use:099`)."""
    vocab = (shapes_data if shapes_data is not None else load_sketch_shapes()).get("shapes") or {}
    text = str(utterance or "").strip()
    tokens = re.findall(r"[a-z]+", text.lower())
    matched_keys: List[str] = []
    for tok in tokens:
        singular = tok[:-1] if tok.endswith("s") and tok[:-1] in vocab else tok
        if singular in vocab and singular not in matched_keys:
            matched_keys.append(singular)

    strokes_world: List[List[Tuple[float, float]]] = []
    svg_paths: List[str] = []

    if matched_keys:
        for key in matched_keys:
            spec = vocab[key]
            for norm_stroke in spec.get("strokes") or []:
                pts_w = [
                    (round(x + float(nx) * width, 2), round(y + float(ny) * height, 2))
                    for nx, ny in norm_stroke
                ]
                if len(pts_w) >= 2:
                    strokes_world.append(pts_w)
                    pts_local = [(round(float(nx) * 100.0, 2), round(float(ny) * 100.0, 2)) for nx, ny in norm_stroke]
                    d = "M " + " L ".join(f"{px} {py}" for px, py in pts_local)
                    svg_paths.append(d)
    else:
        # Deterministic geometric fallback based on utterance hash so any arbitrary phrase draws cleanly
        seed = sum(ord(ch) * (i + 1) for i, ch in enumerate(text or "sketch"))
        sides = 3 + (seed % 5)
        cx, cy, rx, ry = 0.5, 0.5, 0.3, 0.28
        norm_pts: List[Tuple[float, float]] = []
        for idx in range(sides + 1):
            ang = (2.0 * math.pi * idx) / sides - math.pi / 2.0
            norm_pts.append((cx + rx * math.cos(ang), cy + ry * math.sin(ang)))
        pts_w = [(round(x + nx * width, 2), round(y + ny * height, 2)) for nx, ny in norm_pts]
        strokes_world.append(pts_w)
        pts_local = [(round(nx * 100.0, 2), round(ny * 100.0, 2)) for nx, ny in norm_pts]
        svg_paths.append("M " + " L ".join(f"{px} {py}" for px, py in pts_local))

    return {
        "utterance": text,
        "matched_shapes": matched_keys if matched_keys else ["geometric-fallback"],
        "strokes_world": strokes_world,
        "svg_paths": svg_paths,
    }


# ---------------------------------------------------------------------------
# Playable Board Games against an AI (`ledger:use:097`: Tic-Tac-Toe & Chess)
# ---------------------------------------------------------------------------

_TTT_LINES: Tuple[Tuple[int, int, int], ...] = (
    (0, 1, 2), (3, 4, 5), (6, 7, 8),
    (0, 3, 6), (1, 4, 7), (2, 5, 8),
    (0, 4, 8), (2, 4, 6),
)


def _ttt_winner(board: Sequence[str]) -> Optional[str]:
    for a, b, c in _TTT_LINES:
        if board[a] and board[a] == board[b] == board[c]:
            return board[a]
    return None


def _ttt_best_ai_move(board: List[str], ai_mark: str = "O", human_mark: str = "X") -> Optional[int]:
    empties = [i for i, cell in enumerate(board) if not cell]
    if not empties:
        return None
    # 1. Win if possible
    for idx in empties:
        board[idx] = ai_mark
        won = _ttt_winner(board) == ai_mark
        board[idx] = ""
        if won:
            return idx
    # 2. Block human win
    for idx in empties:
        board[idx] = human_mark
        threat = _ttt_winner(board) == human_mark
        board[idx] = ""
        if threat:
            return idx
    # 3. Center, corners, edges
    for pref in (4, 0, 2, 6, 8, 1, 3, 5, 7):
        if pref in empties:
            return pref
    return empties[0]


def _initial_chess_board() -> List[List[str]]:
    # Uppercase = White (human), Lowercase = Black (AI)
    return [
        ["r", "n", "b", "q", "k", "b", "n", "r"],
        ["p", "p", "p", "p", "p", "p", "p", "p"],
        ["", "", "", "", "", "", "", ""],
        ["", "", "", "", "", "", "", ""],
        ["", "", "", "", "", "", "", ""],
        ["", "", "", "", "", "", "", ""],
        ["P", "P", "P", "P", "P", "P", "P", "P"],
        ["R", "N", "B", "Q", "K", "B", "N", "R"],
    ]


def _parse_chess_sq(sq: str) -> Tuple[int, int]:
    s = str(sq or "").strip().lower()
    if len(s) != 2 or s[0] not in "abcdefgh" or s[1] not in "12345678":
        raise ValueError(f"invalid chess square: {sq!r}")
    col = ord(s[0]) - ord("a")
    row = 8 - int(s[1])
    return row, col


def _fmt_chess_sq(row: int, col: int) -> str:
    return f"{chr(ord('a') + col)}{8 - row}"


def _chess_piece_moves(board: List[List[str]], r: int, c: int) -> List[Tuple[int, int]]:
    piece = board[r][c]
    if not piece:
        return []
    is_white = piece.isupper()
    kind = piece.lower()
    moves: List[Tuple[int, int]] = []

    def _in(rr: int, cc: int) -> bool:
        return 0 <= rr < 8 and 0 <= cc < 8

    def _is_enemy(rr: int, cc: int) -> bool:
        t = board[rr][cc]
        return bool(t) and (t.isupper() != is_white)

    def _is_ally(rr: int, cc: int) -> bool:
        t = board[rr][cc]
        return bool(t) and (t.isupper() == is_white)

    if kind == "p":
        step = -1 if is_white else 1
        start_row = 6 if is_white else 1
        if _in(r + step, c) and not board[r + step][c]:
            moves.append((r + step, c))
            if r == start_row and not board[r + 2 * step][c]:
                moves.append((r + 2 * step, c))
        for dc in (-1, 1):
            if _in(r + step, c + dc) and _is_enemy(r + step, c + dc):
                moves.append((r + step, c + dc))
    elif kind == "n":
        for dr, dc in ((-2, -1), (-2, 1), (-1, -2), (-1, 2), (1, -2), (1, 2), (2, -1), (2, 1)):
            nr, nc = r + dr, c + dc
            if _in(nr, nc) and not _is_ally(nr, nc):
                moves.append((nr, nc))
    elif kind == "k":
        for dr in (-1, 0, 1):
            for dc in (-1, 0, 1):
                if dr == 0 and dc == 0:
                    continue
                nr, nc = r + dr, c + dc
                if _in(nr, nc) and not _is_ally(nr, nc):
                    moves.append((nr, nc))
    else:
        dirs: List[Tuple[int, int]] = []
        if kind in ("r", "q"):
            dirs.extend([(-1, 0), (1, 0), (0, -1), (0, 1)])
        if kind in ("b", "q"):
            dirs.extend([(-1, -1), (-1, 1), (1, -1), (1, 1)])
        for dr, dc in dirs:
            nr, nc = r + dr, c + dc
            while _in(nr, nc):
                if _is_ally(nr, nc):
                    break
                moves.append((nr, nc))
                if _is_enemy(nr, nc):
                    break
                nr += dr
                nc += dc
    return moves


_CHESS_VALUES = {"p": 1, "n": 3, "b": 3, "r": 5, "q": 9, "k": 100}


def board_game_new(
    game_type: str = "tic-tac-toe",
    *,
    human_actor: str = "actor:local",
    ai_actor: str = "actor:ai-player",
) -> Dict[str, Any]:
    """Create initial open-DATA state for a playable on-layer board game (`ledger:use:097`)."""
    gtype = str(game_type or "tic-tac-toe").strip().lower()
    if gtype not in ("tic-tac-toe", "chess"):
        raise ValueError(f"unsupported game_type: {game_type!r} (expected 'tic-tac-toe' or 'chess')")
    if gtype == "tic-tac-toe":
        return {
            "gameType": "tic-tac-toe",
            "board": [""] * 9,
            "turn": "X",
            "status": "playing",
            "winner": None,
            "humanActor": str(human_actor),
            "aiActor": str(ai_actor),
            "moves": [],
        }
    return {
        "gameType": "chess",
        "board": _initial_chess_board(),
        "turn": "white",
        "status": "playing",
        "winner": None,
        "humanActor": str(human_actor),
        "aiActor": str(ai_actor),
        "moves": [],
    }


def board_game_move(
    state: Dict[str, Any],
    move: Dict[str, Any],
    *,
    actor: Optional[str] = None,
    ai_reply: bool = True,
) -> Dict[str, Any]:
    """Apply a validated move and optional AI counter-move on a board game (`ledger:use:097`)."""
    st = copy.deepcopy(state)
    gtype = str(st.get("gameType") or "tic-tac-toe").lower()
    if st.get("status") != "playing":
        raise ValueError(f"game already finished ({st.get('status')})")
    mover = str(actor or st.get("humanActor") or "actor:local")

    if gtype == "tic-tac-toe":
        board = list(st["board"])
        idx = int(move.get("cell"))
        if idx < 0 or idx > 8:
            raise ValueError(f"cell out of range: {idx}")
        if board[idx]:
            raise ValueError(f"cell {idx} is already occupied")
        mark = str(st.get("turn") or "X")
        board[idx] = mark
        st["moves"].append({"actor": mover, "mark": mark, "cell": idx, "at": _now_iso()})
        win = _ttt_winner(board)
        if win:
            st["board"] = board
            st["status"] = "won"
            st["winner"] = mover if win == "X" else str(st.get("aiActor") or "actor:ai-player")
            return st
        if all(board):
            st["board"] = board
            st["status"] = "draw"
            st["winner"] = None
            return st

        st["turn"] = "O" if mark == "X" else "X"
        if ai_reply and st["turn"] == "O":
            ai_idx = _ttt_best_ai_move(board, ai_mark="O", human_mark="X")
            if ai_idx is not None:
                board[ai_idx] = "O"
                ai_id = str(st.get("aiActor") or "actor:ai-player")
                st["moves"].append({"actor": ai_id, "mark": "O", "cell": ai_idx, "at": _now_iso()})
                win2 = _ttt_winner(board)
                if win2:
                    st["status"] = "won"
                    st["winner"] = ai_id
                elif all(board):
                    st["status"] = "draw"
                    st["winner"] = None
                else:
                    st["turn"] = "X"
        st["board"] = board
        return st

    # Chess
    board = [list(row) for row in st["board"]]
    fr, fc = _parse_chess_sq(str(move.get("from") or ""))
    tr, tc = _parse_chess_sq(str(move.get("to") or ""))
    piece = board[fr][fc]
    if not piece:
        raise ValueError(f"no piece on {move.get('from')}")
    is_white_turn = st.get("turn", "white") == "white"
    if piece.isupper() != is_white_turn:
        raise ValueError(f"not {('white' if piece.isupper() else 'black')}'s turn")
    legal = _chess_piece_moves(board, fr, fc)
    if (tr, tc) not in legal:
        raise ValueError(f"illegal chess move: {move.get('from')} -> {move.get('to')}")
    captured = board[tr][tc]
    board[tr][tc] = piece
    board[fr][fc] = ""
    if piece == "P" and tr == 0:
        board[tr][tc] = "Q"
    elif piece == "p" and tr == 7:
        board[tr][tc] = "q"
    st["moves"].append({
        "actor": mover,
        "side": "white" if is_white_turn else "black",
        "from": _fmt_chess_sq(fr, fc),
        "to": _fmt_chess_sq(tr, tc),
        "piece": piece,
        "captured": captured or None,
        "at": _now_iso(),
    })
    if captured.lower() == "k":
        st["board"] = board
        st["status"] = "won"
        st["winner"] = mover
        return st
    st["turn"] = "black" if is_white_turn else "white"

    if ai_reply and st["turn"] == "black":
        # Choose highest-scoring deterministic black move (captures > center advancement)
        candidates: List[Tuple[int, int, int, int, int]] = []
        for r in range(8):
            for c in range(8):
                p = board[r][c]
                if p and p.islower():
                    for nr, nc in _chess_piece_moves(board, r, c):
                        cap = board[nr][nc]
                        score = _CHESS_VALUES.get(cap.lower(), 0) * 10
                        if 2 <= nr <= 5 and 2 <= nc <= 5:
                            score += 2
                        if p == "p":
                            score += nr
                        candidates.append((score, r, c, nr, nc))
        if not candidates:
            st["board"] = board
            st["status"] = "draw"
            return st
        candidates.sort(key=lambda t: (-t[0], t[1], t[2], t[3], t[4]))
        _, ar, ac, anr, anc = candidates[0]
        apiece = board[ar][ac]
        acap = board[anr][anc]
        board[anr][anc] = "q" if (apiece == "p" and anr == 7) else apiece
        board[ar][ac] = ""
        ai_id = str(st.get("aiActor") or "actor:ai-player")
        st["moves"].append({
            "actor": ai_id,
            "side": "black",
            "from": _fmt_chess_sq(ar, ac),
            "to": _fmt_chess_sq(anr, anc),
            "piece": apiece,
            "captured": acap or None,
            "at": _now_iso(),
        })
        if acap.lower() == "k":
            st["status"] = "won"
            st["winner"] = ai_id
        else:
            st["turn"] = "white"
    st["board"] = board
    return st


def compute_spatial_audio_params(
    item: Dict[str, Any],
    *,
    viewport_width: float = 1440.0,
    viewport_height: float = 900.0,
) -> Dict[str, Any]:
    """Compute stereo pan (-1..+1) and distance-attenuated gain from item screen position (`ledger:item:082`)."""
    vw = max(1.0, float(viewport_width))
    vh = max(1.0, float(viewport_height))
    cx = float(item.get("x", 0.0)) + float(item.get("width", 200.0)) / 2.0
    cy = float(item.get("y", 0.0)) + float(item.get("height", 120.0)) / 2.0
    nx = (cx / vw) * 2.0 - 1.0
    ny = (cy / vh) * 2.0 - 1.0
    pan = max(-1.0, min(1.0, round(nx, 4)))
    elevation = max(-1.0, min(1.0, round(-ny, 4)))
    dist = math.hypot(nx, ny)
    gain = max(0.25, min(1.0, round(1.0 - 0.35 * min(dist, 2.0), 4)))
    return {
        "item_id": str(item.get("id") or ""),
        "layer_path": str(item.get("layer_path") or "/workspace/default"),
        "center": {"x": round(cx, 2), "y": round(cy, 2)},
        "viewport": {"width": vw, "height": vh},
        "pan": pan,
        "elevation": elevation,
        "gain": gain,
    }

# Open DATA direction vectors for voice grab-and-move parsing (`ledger:item:042`).
VOICE_MOVE_DIRECTIONS: Dict[str, Tuple[float, float]] = {
    "left": (-1.0, 0.0),
    "right": (1.0, 0.0),
    "up": (0.0, -1.0),
    "down": (0.0, 1.0),
}


def parse_voice_move_command(utterance: str, items: Sequence[Dict[str, Any]]) -> Optional[Dict[str, Any]]:
    """Parse a natural-language grab-and-move utterance into a canonical move descriptor (`ledger:item:042`).

    Supports:
    - ``"move <target> right 120"`` / ``"move <target> up 80px"``
    - ``"move <target> to 400, 300"`` / ``"move <target> to 400 300"``
    """
    text = str(utterance or "").strip()
    if not text:
        return None
    low = text.lower()
    if not any(verb in low for verb in ("move ", "grab ", "drag ", "nudge ", "shift ")):
        return None

    # Match target item by id or title (longest title match first).
    matched_item: Optional[Dict[str, Any]] = None
    candidates = sorted(
        items,
        key=lambda row: max(len(str(row.get("title") or "")), len(str(row.get("id") or ""))),
        reverse=True,
    )
    for item in candidates:
        iid = str(item.get("id") or "").lower()
        title = str(item.get("title") or "").lower()
        if (iid and iid in low) or (title and len(title) >= 2 and title in low):
            matched_item = item
            break
    if matched_item is None:
        return None

    to_match = re.search(r"\bto\s+(-?\d+(?:\.\d+)?)\s*[,\s]\s*(-?\d+(?:\.\d+)?)", low)
    if to_match:
        return {
            "item_id": matched_item["id"],
            "mode": "absolute",
            "x": float(to_match.group(1)),
            "y": float(to_match.group(2)),
            "modality": "voice",
        }

    dir_match = re.search(r"\b(left|right|up|down)\s+(?:by\s+)?(\d+(?:\.\d+)?)\s*(?:px|pixels)?\b", low)
    if dir_match:
        direction = dir_match.group(1)
        amount = float(dir_match.group(2))
        vx, vy = VOICE_MOVE_DIRECTIONS[direction]
        return {
            "item_id": matched_item["id"],
            "mode": "delta",
            "dx": vx * amount,
            "dy": vy * amount,
            "modality": "voice",
        }

    return None


def _now_iso() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def _new_id(prefix: str = "item") -> str:
    return f"{prefix}:{uuid.uuid4().hex[:12]}"


def load_item_kinds(path: Path = ITEM_KINDS_PATH) -> Dict[str, Any]:
    with path.open("r", encoding="utf-8") as fh:
        return json.load(fh)


def resolve_item_kind(kind: str, registry: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    reg = registry if registry is not None else load_item_kinds()
    by_kind = {
        str(row["kind"]).strip().lower(): row
        for row in reg.get("kinds", [])
        if isinstance(row, dict) and row.get("kind")
    }
    key = str(kind or "").strip().lower()
    if key in by_kind:
        return {**copy.deepcopy(by_kind[key]), "matched": True}
    fallback = copy.deepcopy(reg.get("fallback", {"kind": "url", "renderer_owner": "link-card", "renderer": "link-card"}))
    fallback["requested_kind"] = key or None
    fallback["matched"] = False
    return fallback


class SpaceBoardStore:
    """Append-only placed-item store speaking ``put``, ``move``, ``resize``, ``select``, ``remove``, ``list``,
    plus attached ``links``, per-item ``comments``, provenance ``reason``/``step_id``, and job/age TTLs."""

    def __init__(
        self,
        store_dir: Optional[Path | str] = None,
        *,
        item_kinds_path: Path = ITEM_KINDS_PATH,
    ) -> None:
        self.store_dir = Path(store_dir) if store_dir is not None else None
        self._kinds_registry = load_item_kinds(item_kinds_path)
        self._events: List[Dict[str, Any]] = []
        self._items: Dict[str, Dict[str, Any]] = {}
        self._links: Dict[str, Dict[str, Any]] = {}
        self._comments: Dict[str, List[Dict[str, Any]]] = {}
        self._reactions: Dict[str, Dict[str, Dict[str, Any]]] = {}
        self._share_links: Dict[str, Dict[str, Any]] = {}
        self._reasons: Dict[str, List[Dict[str, Any]]] = {}
        self._seen: Dict[str, Dict[str, Dict[str, Any]]] = {}
        self._z_counter = 0

        if self.store_dir is not None:
            self.store_dir.mkdir(parents=True, exist_ok=True)
            self._load_existing()

    def _log_path(self) -> Optional[Path]:
        if self.store_dir is None:
            return None
        return self.store_dir / "board-events.jsonl"

    def _append_event(self, event: Dict[str, Any]) -> None:
        self._events.append(event)
        path = self._log_path()
        if path is not None:
            with path.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(event, separators=(",", ":"), ensure_ascii=False) + "\n")

    def _prune_links_for_item(self, item_id: str) -> None:
        stale = [
            lid
            for lid, link in self._links.items()
            if link.get("from_id") == item_id or link.get("to_id") == item_id
        ]
        for lid in stale:
            del self._links[lid]

    def _apply_event(self, event: Dict[str, Any]) -> None:
        op = event.get("op")
        item_id = str(event.get("id") or "")
        if op == "put":
            item = copy.deepcopy(event["item"])
            self._items[item["id"]] = item
            z = item.get("z_index", 0)
            if isinstance(z, int) and z > self._z_counter:
                self._z_counter = z
        elif op == "move" and item_id in self._items:
            self._items[item_id]["x"] = float(event["x"])
            self._items[item_id]["y"] = float(event["y"])
            self._items[item_id]["updated_at"] = event.get("at")
            if event.get("made_by"):
                self._items[item_id]["last_acted_by"] = str(event["made_by"])
            if event.get("modality"):
                self._items[item_id]["last_input_modality"] = str(event["modality"])
        elif op == "resize" and item_id in self._items:
            self._items[item_id]["width"] = float(event["width"])
            self._items[item_id]["height"] = float(event["height"])
            self._items[item_id]["updated_at"] = event.get("at")
            if event.get("made_by"):
                self._items[item_id]["last_acted_by"] = str(event["made_by"])
        elif op == "rotate" and item_id in self._items:
            self._items[item_id]["rotation_deg"] = float(event["rotation_deg"]) % 360.0
            self._items[item_id]["updated_at"] = event.get("at")
            if event.get("made_by"):
                self._items[item_id]["last_acted_by"] = str(event["made_by"])
        elif op == "crop" and item_id in self._items:
            self._items[item_id]["crop"] = copy.deepcopy(event.get("crop"))
            self._items[item_id]["updated_at"] = event.get("at")
            if event.get("made_by"):
                self._items[item_id]["last_acted_by"] = str(event["made_by"])
        elif op == "lock" and item_id in self._items:
            self._items[item_id]["locked"] = True
            self._items[item_id]["locked_by"] = str(event.get("made_by") or self._items[item_id].get("made_by") or "")
            self._items[item_id]["updated_at"] = event.get("at")
        elif op == "unlock" and item_id in self._items:
            self._items[item_id]["locked"] = False
            self._items[item_id]["locked_by"] = None
            self._items[item_id]["updated_at"] = event.get("at")
        elif op == "pin_media" and item_id in self._items:
            self._items[item_id]["media_anchor"] = copy.deepcopy(event.get("media_anchor"))
            self._items[item_id]["updated_at"] = event.get("at")
        elif op == "react" and item_id in self._items:
            reaction = str(event.get("reaction") or "").strip()
            actor = str(event.get("made_by") or "actor:unknown").strip()
            active = bool(event.get("active", True))
            vote = int(event.get("vote", 1))
            bucket = self._reactions.setdefault(item_id, {"reactions": {}, "votes": {}})
            if reaction:
                actors_list = list(bucket["reactions"].get(reaction, []))
                if active:
                    if actor not in actors_list:
                        actors_list.append(actor)
                    bucket["reactions"][reaction] = actors_list
                else:
                    actors_list = [a for a in actors_list if a != actor]
                    if actors_list:
                        bucket["reactions"][reaction] = actors_list
                    else:
                        bucket["reactions"].pop(reaction, None)
            if active and vote != 0:
                bucket["votes"][actor] = vote
            elif not active:
                bucket["votes"].pop(actor, None)
            self._items[item_id]["reactions"] = copy.deepcopy(bucket["reactions"])
            self._items[item_id]["votes"] = copy.deepcopy(bucket["votes"])
        elif op == "select":
            selected_ids = set(event.get("selected_ids") or [])
            for iid, row in self._items.items():
                row["selected"] = iid in selected_ids
                if iid in selected_ids:
                    self._z_counter += 1
                    row["z_index"] = self._z_counter
        elif op == "patch_data" and item_id in self._items:
            existing = self._items[item_id].get("data")
            if event.get("replace"):
                self._items[item_id]["data"] = copy.deepcopy(event.get("data"))
            elif isinstance(existing, dict) and isinstance(event.get("data"), dict):
                merged = copy.deepcopy(existing)
                merged.update(copy.deepcopy(event["data"]))
                self._items[item_id]["data"] = merged
            else:
                self._items[item_id]["data"] = copy.deepcopy(event.get("data"))
            self._items[item_id]["updated_at"] = event.get("at")
            if event.get("made_by"):
                self._items[item_id]["last_acted_by"] = str(event["made_by"])
        elif op == "remove" and item_id in self._items:
            del self._items[item_id]
            self._prune_links_for_item(item_id)
        elif op == "link_items":
            link = copy.deepcopy(event.get("link"))
            if isinstance(link, dict) and link.get("id"):
                self._links[str(link["id"])] = link
        elif op == "unlink_items":
            lid = str(event.get("link_id") or event.get("id") or "")
            self._links.pop(lid, None)
        elif op == "add_comment":
            comment = copy.deepcopy(event.get("comment"))
            if isinstance(comment, dict) and comment.get("item_id"):
                cid_item = str(comment["item_id"])
                self._comments.setdefault(cid_item, []).append(comment)
        elif op == "expire_job":
            removed_ids = event.get("removed_ids")
            if isinstance(removed_ids, list):
                for rid in removed_ids:
                    rid_s = str(rid)
                    if rid_s in self._items:
                        del self._items[rid_s]
                        self._prune_links_for_item(rid_s)
            else:
                target_job = str(event.get("job_id") or "")
                for rid_s in [
                    iid
                    for iid, row in list(self._items.items())
                    if row.get("job_id") == target_job and row.get("ttl_mode") == "job"
                ]:
                    del self._items[rid_s]
                    self._prune_links_for_item(rid_s)
        elif op == "create_share_link":
            rec = copy.deepcopy(event.get("share_link"))
            if isinstance(rec, dict) and rec.get("token"):
                self._share_links[str(rec["token"])] = rec
        elif op == "revoke_share_link":
            tok = str(event.get("token") or "")
            if tok in self._share_links:
                self._share_links[tok]["revoked"] = True
                self._share_links[tok]["revoked_at"] = event.get("at")
                self._share_links[tok]["revoked_by"] = event.get("made_by")
        elif op == "pin_reason":
            rec = copy.deepcopy(event.get("reason_record"))
            if isinstance(rec, dict) and rec.get("item_id"):
                tid = str(rec["item_id"])
                self._reasons.setdefault(tid, []).append(rec)
                if tid in self._items:
                    self._items[tid]["pinned_reasons"] = copy.deepcopy(self._reasons[tid])
                    self._items[tid]["updated_at"] = event.get("at")
        elif op == "record_seen":
            tid = str(event.get("item_id") or "")
            actor_id = str(event.get("actor_id") or "").strip()
            if tid and actor_id:
                bucket = self._seen.setdefault(tid, {})
                at = str(event.get("at") or _now_iso())
                surface = str(event.get("surface") or "layer")
                if actor_id in bucket:
                    bucket[actor_id]["last_seen_at"] = at
                    bucket[actor_id]["count"] = int(bucket[actor_id].get("count", 1)) + 1
                    bucket[actor_id]["surface"] = surface
                else:
                    bucket[actor_id] = {
                        "actor_id": actor_id,
                        "first_seen_at": at,
                        "last_seen_at": at,
                        "count": 1,
                        "surface": surface,
                    }
                if tid in self._items:
                    self._items[tid]["seen_by"] = copy.deepcopy(list(bucket.values()))

    def _load_existing(self) -> None:
        path = self._log_path()
        if path is None or not path.exists():
            return
        with path.open("r", encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                try:
                    ev = json.loads(line)
                    if isinstance(ev, dict):
                        self._events.append(ev)
                        self._apply_event(ev)
                except json.JSONDecodeError:
                    continue

    def put(
        self,
        *,
        kind: str,
        x: float = 120.0,
        y: float = 120.0,
        width: Optional[float] = None,
        height: Optional[float] = None,
        data: Any = None,
        title: Optional[str] = None,
        layer_path: str = "/default",
        made_by: str = "actor:unknown",
        item_id: Optional[str] = None,
        reason: Optional[str] = None,
        step_id: Optional[str] = None,
        job_id: Optional[str] = None,
        ttl_mode: Optional[str] = None,
        fade_policy: Optional[Dict[str, Any]] = None,
    ) -> Dict[str, Any]:
        descriptor = resolve_item_kind(kind, self._kinds_registry)
        default_size = descriptor.get("default_size") or {"width": 360, "height": 240}
        now = _now_iso()
        self._z_counter += 1
        iid = str(item_id or _new_id("item"))
        item: Dict[str, Any] = {
            "id": iid,
            "kind": str(kind or descriptor.get("kind") or "url"),
            "renderer_owner": descriptor["renderer_owner"],
            "renderer": descriptor["renderer"],
            "supports_improve": bool(descriptor.get("supports_improve", False)),
            "layer_path": str(layer_path),
            "made_by": str(made_by),
            "title": str(title) if title is not None else descriptor.get("label", str(kind)),
            "x": float(x),
            "y": float(y),
            "width": float(width if width is not None else default_size.get("width", 360)),
            "height": float(height if height is not None else default_size.get("height", 240)),
            "rotation_deg": 0.0,
            "crop": None,
            "locked": False,
            "locked_by": None,
            "media_anchor": None,
            "data": copy.deepcopy(data if data is not None else {}),
            "selected": False,
            "z_index": self._z_counter,
            "created_at": now,
            "updated_at": now,
        }
        if reason is not None:
            item["reason"] = str(reason)
        if step_id is not None:
            item["step_id"] = str(step_id)
        if job_id is not None:
            item["job_id"] = str(job_id)
        if ttl_mode is not None:
            mode_norm = str(ttl_mode).strip().lower()
            if mode_norm not in ("job", "age"):
                raise ValueError(f"ttl_mode must be 'job' or 'age', got {ttl_mode!r}")
            item["ttl_mode"] = mode_norm
        if fade_policy is not None:
            if not isinstance(fade_policy, dict):
                raise ValueError("fade_policy must be a dict")
            item["fade_policy"] = copy.deepcopy(fade_policy)
        ev = {"op": "put", "id": iid, "at": now, "made_by": made_by, "item": item}
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(self._items[iid])

    def link_items(
        self,
        from_id: str,
        to_id: str,
        *,
        label: str = "",
        made_by: str = "actor:local",
        link_id: Optional[str] = None,
    ) -> Dict[str, Any]:
        src = str(from_id or "").strip()
        dst = str(to_id or "").strip()
        if src not in self._items:
            raise KeyError(f"Unknown source board item: {src}")
        if dst not in self._items:
            raise KeyError(f"Unknown target board item: {dst}")
        now = _now_iso()
        lid = str(link_id or _new_id("link"))
        link: Dict[str, Any] = {
            "id": lid,
            "from_id": src,
            "to_id": dst,
            "label": str(label or ""),
            "made_by": str(made_by or "actor:local"),
            "created_at": now,
        }
        ev = {"op": "link_items", "id": lid, "at": now, "made_by": link["made_by"], "link": link}
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(self._links[lid])

    def unlink_items(self, link_id: str, *, made_by: Optional[str] = None) -> bool:
        lid = str(link_id or "").strip()
        if lid not in self._links:
            return False
        ev = {"op": "unlink_items", "link_id": lid, "at": _now_iso(), "made_by": made_by}
        self._append_event(ev)
        self._apply_event(ev)
        return True

    def list_links(self, *, item_id: Optional[str] = None) -> List[Dict[str, Any]]:
        rows = list(self._links.values())
        if item_id is not None:
            rows = [r for r in rows if r.get("from_id") == item_id or r.get("to_id") == item_id]
        rows.sort(key=lambda r: (str(r.get("created_at") or ""), str(r.get("id") or "")))
        return copy.deepcopy(rows)

    def add_comment(
        self,
        item_id: str,
        text: str,
        *,
        made_by: str = "actor:local",
        parent_comment_id: Optional[str] = None,
        comment_id: Optional[str] = None,
    ) -> Dict[str, Any]:
        iid = str(item_id or "").strip()
        if iid not in self._items:
            raise KeyError(f"Unknown board item: {iid}")
        body = str(text or "").strip()
        if not body:
            raise ValueError("Comment text must be non-empty")
        now = _now_iso()
        cid = str(comment_id or _new_id("comment"))
        comment: Dict[str, Any] = {
            "id": cid,
            "item_id": iid,
            "text": body,
            "made_by": str(made_by or "actor:local"),
            "parent_comment_id": str(parent_comment_id) if parent_comment_id is not None else None,
            "created_at": now,
        }
        ev = {"op": "add_comment", "id": cid, "item_id": iid, "at": now, "made_by": comment["made_by"], "comment": comment}
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(comment)

    def list_comments(self, item_id: str) -> List[Dict[str, Any]]:
        return copy.deepcopy(self._comments.get(str(item_id), []))

    def all_comments(self) -> Dict[str, List[Dict[str, Any]]]:
        return copy.deepcopy(self._comments)

    def expire_job(self, job_id: str, *, made_by: str = "actor:system") -> List[str]:
        jid = str(job_id or "").strip()
        if not jid:
            return []
        removed_ids = [
            iid
            for iid, row in self._items.items()
            if row.get("job_id") == jid and row.get("ttl_mode") == "job"
        ]
        if not removed_ids:
            return []
        ev = {
            "op": "expire_job",
            "job_id": jid,
            "removed_ids": removed_ids,
            "at": _now_iso(),
            "made_by": str(made_by or "actor:system"),
        }
        self._append_event(ev)
        self._apply_event(ev)
        return list(removed_ids)

    def _assert_can_mutate(self, item_id: str, actor: Optional[str], *, allow_system: bool = False) -> Dict[str, Any]:
        if item_id not in self._items:
            raise KeyError(f"Unknown board item: {item_id}")
        item = self._items[item_id]
        if item.get("locked"):
            owner = str(item.get("locked_by") or item.get("made_by") or "").strip()
            acting = str(actor or "").strip()
            if allow_system and acting == "actor:system":
                return item
            if not acting or (owner and acting != owner):
                raise PermissionError(
                    f"Board item {item_id} is locked by its maker {owner!r}; actor {acting!r} cannot change it"
                )
        return item

    def lock(self, item_id: str, *, made_by: str) -> Dict[str, Any]:
        """Lock an item so only its maker can modify or unlock it (`ledger:item:046`)."""
        if item_id not in self._items:
            raise KeyError(f"Unknown board item: {item_id}")
        item = self._items[item_id]
        owner = str(item.get("made_by") or "").strip()
        acting = str(made_by or "").strip()
        if owner and acting != owner:
            raise PermissionError(f"Only maker {owner!r} can lock item {item_id}, not {acting!r}")
        ev = {"op": "lock", "id": item_id, "at": _now_iso(), "made_by": acting or owner}
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(self._items[item_id])

    def unlock(self, item_id: str, *, made_by: str) -> Dict[str, Any]:
        """Unlock a locked item; refused unless requested by its maker (`ledger:item:046`)."""
        self._assert_can_mutate(item_id, made_by)
        ev = {"op": "unlock", "id": item_id, "at": _now_iso(), "made_by": str(made_by)}
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(self._items[item_id])

    def move(
        self,
        item_id: str,
        x: float,
        y: float,
        *,
        made_by: Optional[str] = None,
        modality: Optional[str] = None,
        allow_system: bool = False,
    ) -> Dict[str, Any]:
        self._assert_can_mutate(item_id, made_by, allow_system=allow_system)
        ev: Dict[str, Any] = {"op": "move", "id": item_id, "x": float(x), "y": float(y), "at": _now_iso(), "made_by": made_by}
        if modality:
            ev["modality"] = str(modality).strip().lower()
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(self._items[item_id])

    def move_by(
        self,
        item_id: str,
        dx: float,
        dy: float,
        *,
        made_by: Optional[str] = None,
        modality: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Grab-and-move an item by relative delta `(dx, dy)` across finger, mouse, or voice (`ledger:item:042`)."""
        item = self._assert_can_mutate(item_id, made_by)
        return self.move(
            item_id,
            float(item["x"]) + float(dx),
            float(item["y"]) + float(dy),
            made_by=made_by,
            modality=modality,
        )

    def resize(self, item_id: str, width: float, height: float, *, made_by: Optional[str] = None) -> Dict[str, Any]:
        self._assert_can_mutate(item_id, made_by)
        w = max(80.0, float(width))
        h = max(60.0, float(height))
        ev = {"op": "resize", "id": item_id, "width": w, "height": h, "at": _now_iso(), "made_by": made_by}
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(self._items[item_id])

    def rotate(self, item_id: str, rotation_deg: float, *, made_by: Optional[str] = None) -> Dict[str, Any]:
        """Rotate a placed board item in degrees (`ledger:item:043`)."""
        self._assert_can_mutate(item_id, made_by)
        angle = float(rotation_deg) % 360.0
        ev = {"op": "rotate", "id": item_id, "rotation_deg": angle, "at": _now_iso(), "made_by": made_by}
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(self._items[item_id])

    def crop(
        self,
        item_id: str,
        *,
        x: float = 0.0,
        y: float = 0.0,
        width: float = 1.0,
        height: float = 1.0,
        unit: str = "ratio",
        clear: bool = False,
        made_by: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Crop a placed board item (`ledger:item:043`). Supports normalized ``ratio`` (0..1) or ``px`` bounds."""
        self._assert_can_mutate(item_id, made_by)
        if clear:
            crop_spec: Optional[Dict[str, Any]] = None
        else:
            unit_norm = str(unit or "ratio").strip().lower()
            if unit_norm not in ("ratio", "px"):
                raise ValueError(f"crop unit must be 'ratio' or 'px', got {unit!r}")
            cx = max(0.0, float(x))
            cy = max(0.0, float(y))
            cw = max(0.0, float(width))
            ch = max(0.0, float(height))
            if unit_norm == "ratio":
                cx = min(1.0, cx)
                cy = min(1.0, cy)
                cw = min(1.0 - cx, cw)
                ch = min(1.0 - cy, ch)
            crop_spec = {"x": cx, "y": cy, "width": cw, "height": ch, "unit": unit_norm}
        ev = {"op": "crop", "id": item_id, "crop": crop_spec, "at": _now_iso(), "made_by": made_by}
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(self._items[item_id])

    def select(self, item_ids: Optional[List[str]] = None, *, made_by: Optional[str] = None) -> List[str]:
        valid = [iid for iid in (item_ids or []) if iid in self._items]
        ev = {"op": "select", "selected_ids": valid, "at": _now_iso(), "made_by": made_by}
        self._append_event(ev)
        self._apply_event(ev)
        return valid

    def select_by_actor(
        self,
        target_actor: str,
        *,
        acting_actor: Optional[str] = None,
        layer_path: Optional[str] = None,
    ) -> List[str]:
        """Select all items created by ``target_actor`` so ``acting_actor`` can act on them (`ledger:item:045`)."""
        wanted = str(target_actor or "").strip()
        ids = [
            iid
            for iid, row in self._items.items()
            if str(row.get("made_by") or "").strip() == wanted
            and (layer_path is None or row.get("layer_path") == layer_path)
        ]
        return self.select(ids, made_by=acting_actor or wanted)

    def act_on_selected(
        self,
        action: str,
        *,
        acting_actor: str,
        dx: float = 0.0,
        dy: float = 0.0,
        width: Optional[float] = None,
        height: Optional[float] = None,
        rotation_deg: Optional[float] = None,
        crop: Optional[Dict[str, Any]] = None,
        data: Optional[Dict[str, Any]] = None,
        reaction: Optional[str] = None,
        modality: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Act on currently selected items (including another actor's unlocked items), skipping locked ones (`ledger:item:045`)."""
        selected_ids = [iid for iid, row in self._items.items() if row.get("selected")]
        acted: List[Dict[str, Any]] = []
        refused_locked: List[str] = []
        act = str(action or "").strip().lower()

        for iid in selected_ids:
            try:
                if act == "move_by":
                    acted.append(self.move_by(iid, dx, dy, made_by=acting_actor, modality=modality))
                elif act == "resize" and width is not None and height is not None:
                    acted.append(self.resize(iid, width, height, made_by=acting_actor))
                elif act == "rotate" and rotation_deg is not None:
                    acted.append(self.rotate(iid, rotation_deg, made_by=acting_actor))
                elif act == "crop" and isinstance(crop, dict):
                    acted.append(
                        self.crop(
                            iid,
                            x=float(crop.get("x", 0.0)),
                            y=float(crop.get("y", 0.0)),
                            width=float(crop.get("width", 1.0)),
                            height=float(crop.get("height", 1.0)),
                            unit=str(crop.get("unit", "ratio")),
                            made_by=acting_actor,
                        )
                    )
                elif act == "patch_data" and data is not None:
                    acted.append(self.patch_data(iid, data, made_by=acting_actor))
                elif act == "react" and reaction:
                    self.react(iid, reaction, made_by=acting_actor, toggle=False)
                    acted.append(copy.deepcopy(self._items[iid]))
                else:
                    raise ValueError(f"Unsupported cross-actor action: {action!r}")
            except PermissionError:
                refused_locked.append(iid)

        return {
            "acting_actor": acting_actor,
            "selected_count": len(selected_ids),
            "acted_items": acted,
            "refused_locked_ids": refused_locked,
        }

    def pin_to_window(
        self,
        item_id: str,
        window_id: str,
        window_frame: Dict[str, Any],
        *,
        element: Optional[Dict[str, Any]] = None,
        made_by: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Pin any board item to an external window so it follows live window moves/resizes (`ledger:item:047`)."""
        item = self._assert_can_mutate(item_id, made_by)
        wx = float(window_frame.get("x", 0.0))
        wy = float(window_frame.get("y", 0.0))
        ww = max(1.0, float(window_frame.get("width", 1.0)))
        wh = max(1.0, float(window_frame.get("height", 1.0)))
        rel_box = {
            "rx": round((float(item["x"]) - wx) / ww, 6),
            "ry": round((float(item["y"]) - wy) / wh, 6),
            "rw": round(float(item["width"]) / ww, 6),
            "rh": round(float(item["height"]) / wh, 6),
        }
        anchor: Dict[str, Any] = {
            "window_id": str(window_id),
            "region": {
                "space": "window",
                "window_id": str(window_id),
                "window_frame": {"x": wx, "y": wy, "width": ww, "height": wh},
                "rel_box": rel_box,
                "box": {"x": float(item["x"]), "y": float(item["y"]), "width": float(item["width"]), "height": float(item["height"])},
            },
            "scroll_offset": {"dx": 0.0, "dy": 0.0},
        }
        if isinstance(element, dict):
            anchor["element"] = copy.deepcopy(element)
        return self.patch_data(item_id, {"window_anchor": anchor}, made_by=made_by or item.get("made_by"))

    def unpin_from_window(self, item_id: str, *, made_by: Optional[str] = None) -> Dict[str, Any]:
        self._assert_can_mutate(item_id, made_by)
        return self.patch_data(item_id, {"window_anchor": None}, made_by=made_by)

    def sync_window_bounds(
        self,
        window_id: str,
        new_frame: Dict[str, Any],
        *,
        scroll_dx: float = 0.0,
        scroll_dy: float = 0.0,
        made_by: str = "actor:system",
    ) -> List[Dict[str, Any]]:
        """Translate all board items pinned to ``window_id`` when the window moves, resizes, or scrolls (`ledger:item:047`)."""
        nx = float(new_frame.get("x", 0.0))
        ny = float(new_frame.get("y", 0.0))
        nw = max(1.0, float(new_frame.get("width", 1.0)))
        nh = max(1.0, float(new_frame.get("height", 1.0)))
        sdx = float(scroll_dx)
        sdy = float(scroll_dy)
        moved: List[Dict[str, Any]] = []
        for iid, item in list(self._items.items()):
            data = item.get("data") if isinstance(item.get("data"), dict) else {}
            anchor = data.get("window_anchor")
            if not isinstance(anchor, dict) or str(anchor.get("window_id") or "") != str(window_id):
                continue
            region = anchor.get("region") if isinstance(anchor.get("region"), dict) else {}
            rel = region.get("rel_box") if isinstance(region.get("rel_box"), dict) else None
            if rel is not None:
                next_x = round(nx + float(rel["rx"]) * nw - sdx, 2)
                next_y = round(ny + float(rel["ry"]) * nh - sdy, 2)
            elif isinstance(region.get("window_frame"), dict):
                old = region["window_frame"]
                next_x = round(float(item["x"]) + (nx - float(old.get("x", nx))) - sdx, 2)
                next_y = round(float(item["y"]) + (ny - float(old.get("y", ny))) - sdy, 2)
            else:
                continue
            self.move(iid, next_x, next_y, made_by=made_by, allow_system=True)
            next_anchor = copy.deepcopy(anchor)
            next_region = copy.deepcopy(region)
            next_region["window_frame"] = {"x": nx, "y": ny, "width": nw, "height": nh}
            next_region["box"] = {"x": next_x, "y": next_y, "width": float(item["width"]), "height": float(item["height"])}
            next_anchor["region"] = next_region
            next_anchor["scroll_offset"] = {"dx": sdx, "dy": sdy}
            updated = self.patch_data(iid, {"window_anchor": next_anchor}, made_by=made_by, allow_system=True)
            moved.append(updated)
        return moved

    def pin_to_media_moment(
        self,
        item_id: str,
        media_ref: str,
        time_ms: float,
        duration_ms: float = 3000.0,
        *,
        made_by: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Pin a board item to a specific timestamp in a video or audio file (`ledger:item:048`)."""
        self._assert_can_mutate(item_id, made_by)
        anchor = {
            "media_ref": str(media_ref),
            "time_ms": max(0.0, float(time_ms)),
            "duration_ms": max(0.0, float(duration_ms)),
        }
        ev = {"op": "pin_media", "id": item_id, "media_anchor": anchor, "at": _now_iso(), "made_by": made_by}
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(self._items[item_id])

    def react(
        self,
        item_id: str,
        reaction: str,
        *,
        made_by: str,
        vote: int = 1,
        toggle: bool = True,
    ) -> Dict[str, Any]:
        """Vote or react on a board item — identical for people, AIs, and scripts (`ledger:item:056`)."""
        if item_id not in self._items:
            raise KeyError(f"Unknown board item: {item_id}")
        react_key = str(reaction or "").strip()
        actor = str(made_by or "").strip()
        if not react_key:
            raise ValueError("Reaction must be non-empty")
        if not actor:
            raise ValueError("made_by actor must be non-empty")
        bucket = self._reactions.get(item_id, {"reactions": {}, "votes": {}})
        already = actor in bucket.get("reactions", {}).get(react_key, [])
        active = (not already) if toggle else True
        ev = {
            "op": "react",
            "id": item_id,
            "reaction": react_key,
            "vote": int(vote),
            "active": active,
            "at": _now_iso(),
            "made_by": actor,
        }
        self._append_event(ev)
        self._apply_event(ev)
        return self.list_reactions(item_id)

    def list_reactions(self, item_id: str) -> Dict[str, Any]:
        bucket = self._reactions.get(str(item_id), {"reactions": {}, "votes": {}})
        votes = copy.deepcopy(bucket.get("votes", {}))
        return {
            "item_id": str(item_id),
            "reactions": copy.deepcopy(bucket.get("reactions", {})),
            "votes": votes,
            "score": sum(int(v) for v in votes.values()),
        }

    def all_reactions(self) -> Dict[str, Dict[str, Any]]:
        return {iid: self.list_reactions(iid) for iid in self._reactions}

    def create_slide_from_layer(
        self,
        layer_path: str,
        *,
        title: Optional[str] = None,
        target_layer_path: str = "/slides",
        made_by: str = "actor:local",
        marks: Optional[Sequence[Dict[str, Any]]] = None,
        padding: float = 24.0,
    ) -> Dict[str, Any]:
        """Turn a whole layer into a canonical ``slide-frame`` board item (`ledger:item:051`)."""
        layer_items = self.list(layer_path=layer_path)
        layer_marks = [
            copy.deepcopy(m)
            for m in (marks or [])
            if isinstance(m, dict) and (m.get("layer_path") == layer_path or m.get("layerPath") == layer_path)
        ]
        layer_item_ids = {row["id"] for row in layer_items}
        layer_links = [
            link
            for link in self.list_links()
            if link.get("from_id") in layer_item_ids and link.get("to_id") in layer_item_ids
        ]

        xs: List[float] = []
        ys: List[float] = []
        for row in layer_items:
            xs.extend([float(row["x"]), float(row["x"]) + float(row["width"])])
            ys.extend([float(row["y"]), float(row["y"]) + float(row["height"])])
        for mk in layer_marks:
            for pt in mk.get("points") or []:
                vals = pt.get("values") if isinstance(pt, dict) else None
                if isinstance(vals, (list, tuple)) and len(vals) >= 2:
                    xs.append(float(vals[0]))
                    ys.append(float(vals[1]))

        if xs and ys:
            min_x = min(xs) - padding
            min_y = min(ys) - padding
            bounds_w = max(320.0, (max(xs) - min(xs)) + 2.0 * padding)
            bounds_h = max(200.0, (max(ys) - min(ys)) + 2.0 * padding)
        else:
            min_x, min_y, bounds_w, bounds_h = 80.0, 80.0, 960.0, 540.0

        slide_title = title or f"Slide · {layer_path}"
        return self.put(
            kind="slide-frame",
            x=round(min_x, 2),
            y=round(min_y, 2),
            width=round(min(bounds_w, 960.0), 2),
            height=round(min(bounds_h, 540.0), 2),
            title=slide_title,
            layer_path=target_layer_path,
            made_by=made_by,
            reason=f"Captured layer {layer_path} into a slide frame",
            data={
                "source_layer_path": layer_path,
                "bounds": {"x": round(min_x, 2), "y": round(min_y, 2), "width": round(bounds_w, 2), "height": round(bounds_h, 2)},
                "item_count": len(layer_items),
                "mark_count": len(layer_marks),
                "link_count": len(layer_links),
                "item_ids": [row["id"] for row in layer_items],
                "items_snapshot": layer_items,
                "marks_snapshot": layer_marks,
                "links_snapshot": layer_links,
                "captured_at": _now_iso(),
            },
        )

    def search(
        self,
        query: str,
        *,
        mode: str = "all",
        layer_path: Optional[str] = None,
    ) -> List[Dict[str, Any]]:
        """Search items across all layers by words, look, or sound (`ledger:item:061`)."""
        q = str(query or "").strip().lower()
        if not q:
            return []
        m = str(mode or "all").strip().lower()
        hits: List[Dict[str, Any]] = []

        for item in self.list(layer_path=layer_path):
            data = item.get("data") if isinstance(item.get("data"), dict) else {}
            matched_modalities: List[str] = []
            matched_fields: List[str] = []
            score = 0

            if m in ("all", "words"):
                word_fields: List[Tuple[str, Any]] = [
                    ("title", item.get("title")),
                    ("reason", item.get("reason")),
                    ("made_by", item.get("made_by")),
                    ("layer_path", item.get("layer_path")),
                    ("data.text", data.get("text")),
                    ("data.body", data.get("body")),
                    ("data.content", data.get("content")),
                    ("data.ocr", data.get("ocr")),
                    ("data.code", data.get("code")),
                    ("data.markdown", data.get("markdown")),
                    ("data.summary", data.get("summary")),
                ]
                for fname, val in word_fields:
                    if val and q in str(val).lower():
                        if "words" not in matched_modalities:
                            matched_modalities.append("words")
                        matched_fields.append(fname)
                        score += 3 if fname == "title" else 2
                for c in self._comments.get(item["id"], []):
                    if q in str(c.get("text") or "").lower():
                        if "words" not in matched_modalities:
                            matched_modalities.append("words")
                        matched_fields.append("comments")
                        score += 1
                        break

            if m in ("all", "look"):
                look_fields: List[Tuple[str, Any]] = [
                    ("kind", item.get("kind")),
                    ("renderer", item.get("renderer")),
                    ("data.color", data.get("color")),
                    ("data.palette", data.get("palette")),
                    ("data.theme", data.get("theme")),
                    ("data.look_ref", data.get("look_ref")),
                    ("data.visual_description", data.get("visual_description")),
                    ("data.tags", " ".join(str(t) for t in data.get("tags", [])) if isinstance(data.get("tags"), list) else data.get("tags")),
                ]
                for fname, val in look_fields:
                    if val and q in str(val).lower():
                        if "look" not in matched_modalities:
                            matched_modalities.append("look")
                        matched_fields.append(fname)
                        score += 2

            if m in ("all", "sound"):
                ma = item.get("media_anchor") if isinstance(item.get("media_anchor"), dict) else {}
                sound_fields: List[Tuple[str, Any]] = [
                    ("data.transcript", data.get("transcript")),
                    ("data.utterance", data.get("utterance")),
                    ("data.caption", data.get("caption")),
                    ("data.audio_cue", data.get("audio_cue")),
                    ("data.voice", data.get("voice")),
                    ("data.speaker", data.get("speaker")),
                    ("media_anchor.media_ref", ma.get("media_ref")),
                ]
                for fname, val in sound_fields:
                    if val and q in str(val).lower():
                        if "sound" not in matched_modalities:
                            matched_modalities.append("sound")
                        matched_fields.append(fname)
                        score += 2

            if matched_modalities:
                hits.append(
                    {
                        "entity_type": "item",
                        "id": item["id"],
                        "layer_path": item.get("layer_path"),
                        "made_by": item.get("made_by"),
                        "score": score,
                        "matched_modalities": matched_modalities,
                        "matched_fields": matched_fields,
                        "item": item,
                    }
                )

        hits.sort(key=lambda h: (-h["score"], str(h["layer_path"] or ""), str(h["id"])))
        return hits

    def auto_arrange(
        self,
        layout: str,
        *,
        layer_path: Optional[str] = None,
        item_ids: Optional[Sequence[str]] = None,
        origin_x: float = 80.0,
        origin_y: float = 80.0,
        gap_x: float = 28.0,
        gap_y: float = 28.0,
        columns: int = 3,
        made_by: str = "actor:local",
    ) -> Dict[str, Any]:
        """Auto-arrange board items into ``grid``, ``flow`` (link-ordered DAG), or ``timeline`` (`ledger:item:070`)."""
        mode = str(layout or "").strip().lower()
        if mode not in ("grid", "flow", "timeline"):
            raise ValueError(f"auto_arrange layout must be 'grid', 'flow', or 'timeline', got {layout!r}")

        rows = self.list(layer_path=layer_path)
        if item_ids is not None:
            wanted = set(item_ids)
            rows = [r for r in rows if r["id"] in wanted]

        movable: List[Dict[str, Any]] = []
        skipped_locked: List[str] = []
        for r in rows:
            if r.get("locked") and str(r.get("locked_by") or r.get("made_by") or "") != str(made_by):
                skipped_locked.append(r["id"])
            else:
                movable.append(r)

        positions: Dict[str, Tuple[float, float]] = {}

        if mode == "grid":
            cols = max(1, int(columns))
            col_widths: Dict[int, float] = {}
            row_heights: Dict[int, float] = {}
            for idx, r in enumerate(movable):
                c = idx % cols
                rw = idx // cols
                col_widths[c] = max(col_widths.get(c, 0.0), float(r["width"]))
                row_heights[rw] = max(row_heights.get(rw, 0.0), float(r["height"]))
            for idx, r in enumerate(movable):
                c = idx % cols
                rw = idx // cols
                px = origin_x + sum(col_widths.get(i, 360.0) + gap_x for i in range(c))
                py = origin_y + sum(row_heights.get(j, 240.0) + gap_y for j in range(rw))
                positions[r["id"]] = (round(px, 2), round(py, 2))

        elif mode == "flow":
            id_set = {r["id"] for r in movable}
            by_id = {r["id"]: r for r in movable}
            indeg: Dict[str, int] = {iid: 0 for iid in id_set}
            adj: Dict[str, List[str]] = {iid: [] for iid in id_set}
            for link in self.list_links():
                u, v = link.get("from_id"), link.get("to_id")
                if u in id_set and v in id_set and u != v:
                    adj[u].append(v)
                    indeg[v] += 1
            depth: Dict[str, int] = {iid: 0 for iid in id_set}
            queue = sorted(iid for iid, deg in indeg.items() if deg == 0)
            visited: set[str] = set()
            while queue:
                u = queue.pop(0)
                if u in visited:
                    continue
                visited.add(u)
                for v in sorted(adj[u]):
                    depth[v] = max(depth[v], depth[u] + 1)
                    indeg[v] -= 1
                    if indeg[v] <= 0:
                        queue.append(v)
            # Any cycle remainder gets deterministic depth after max
            for iid in sorted(id_set - visited):
                depth[iid] = max(depth.values(), default=0) + 1

            columns_by_depth: Dict[int, List[Dict[str, Any]]] = {}
            for iid in sorted(id_set):
                columns_by_depth.setdefault(depth[iid], []).append(by_id[iid])

            cur_x = origin_x
            for d in sorted(columns_by_depth.keys()):
                col_items = columns_by_depth[d]
                cur_y = origin_y
                max_w = 0.0
                for item in col_items:
                    positions[item["id"]] = (round(cur_x, 2), round(cur_y, 2))
                    cur_y += float(item["height"]) + gap_y
                    max_w = max(max_w, float(item["width"]))
                cur_x += max_w + gap_x

        elif mode == "timeline":
            def _timeline_key(item: Dict[str, Any]) -> Tuple[int, float, str, str]:
                ma = item.get("media_anchor")
                if isinstance(ma, dict) and ma.get("time_ms") is not None:
                    return (0, float(ma["time_ms"]), str(item.get("created_at") or ""), item["id"])
                return (1, 0.0, str(item.get("created_at") or ""), item["id"])

            ordered = sorted(movable, key=_timeline_key)
            cur_x = origin_x
            for item in ordered:
                positions[item["id"]] = (round(cur_x, 2), round(origin_y, 2))
                cur_x += float(item["width"]) + gap_x

        moved_items: List[Dict[str, Any]] = []
        for r in movable:
            nx, ny = positions[r["id"]]
            moved_items.append(self.move(r["id"], nx, ny, made_by=made_by, modality="auto-arrange"))

        return {
            "layout": mode,
            "moved_count": len(moved_items),
            "items": moved_items,
            "skipped_locked_ids": skipped_locked,
        }

    def patch_data(
        self,
        item_id: str,
        data: Any,
        *,
        made_by: Optional[str] = None,
        allow_system: bool = False,
    ) -> Dict[str, Any]:
        self._assert_can_mutate(item_id, made_by, allow_system=allow_system)
        ev = {"op": "patch_data", "id": item_id, "data": copy.deepcopy(data), "at": _now_iso(), "made_by": made_by}
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(self._items[item_id])

    def remove(self, item_id: str, *, made_by: Optional[str] = None) -> bool:
        if item_id not in self._items:
            return False
        self._assert_can_mutate(item_id, made_by)
        ev = {"op": "remove", "id": item_id, "at": _now_iso(), "made_by": made_by}
        self._append_event(ev)
        self._apply_event(ev)
        return True

    def undo_by_actor(
        self,
        made_by: str,
        *,
        count: int = 1,
        actor: Optional[str] = None,
    ) -> List[Dict[str, Any]]:
        """Append-only actor-scoped undo (`ledger:item:096`).

        Reverts up to ``count`` of ``made_by``'s most recent reversible board
        operations (``put``, ``move``, ``resize``, ``patch_data``, ``remove``)
        by appending inverse events without touching any other actor's work.
        """
        target_actor = str(made_by or "").strip()
        if not target_actor or count <= 0:
            return []

        requested_by = str(actor or target_actor)
        undone_indices: set[int] = {
            int(ev["undo_of_event_index"])
            for ev in self._events
            if isinstance(ev, dict) and isinstance(ev.get("undo_of_event_index"), int)
        }

        # Replay historical states before each event so inverse ops restore exact prior values.
        sim_items: Dict[str, Dict[str, Any]] = {}
        pre_states: List[Optional[Dict[str, Any]]] = []
        for ev in self._events:
            iid = str(ev.get("id") or "")
            pre_states.append(copy.deepcopy(sim_items.get(iid)) if iid else None)
            op = ev.get("op")
            if op == "put" and isinstance(ev.get("item"), dict):
                sim_items[ev["item"]["id"]] = copy.deepcopy(ev["item"])
            elif op == "move" and iid in sim_items:
                sim_items[iid]["x"] = float(ev["x"])
                sim_items[iid]["y"] = float(ev["y"])
            elif op == "resize" and iid in sim_items:
                sim_items[iid]["width"] = float(ev["width"])
                sim_items[iid]["height"] = float(ev["height"])
            elif op == "rotate" and iid in sim_items:
                sim_items[iid]["rotation_deg"] = float(ev["rotation_deg"]) % 360.0
            elif op == "crop" and iid in sim_items:
                sim_items[iid]["crop"] = copy.deepcopy(ev.get("crop"))
            elif op == "patch_data" and iid in sim_items:
                if ev.get("replace"):
                    sim_items[iid]["data"] = copy.deepcopy(ev.get("data"))
                elif isinstance(sim_items[iid].get("data"), dict) and isinstance(ev.get("data"), dict):
                    merged = copy.deepcopy(sim_items[iid]["data"])
                    merged.update(copy.deepcopy(ev["data"]))
                    sim_items[iid]["data"] = merged
                else:
                    sim_items[iid]["data"] = copy.deepcopy(ev.get("data"))
            elif op == "remove" and iid in sim_items:
                del sim_items[iid]

        # Re-open any event that was later redone so repeated undo->redo->undo works cleanly!
        redone_undo_indices: set[int] = {
            int(ev["redo_of_undo_index"])
            for ev in self._events
            if isinstance(ev, dict) and ev.get("is_redo") and isinstance(ev.get("redo_of_undo_index"), int)
        }
        active_undone: set[int] = set()
        for eidx, ev in enumerate(self._events):
            if ev.get("is_undo") and isinstance(ev.get("undo_of_event_index"), int) and eidx not in redone_undo_indices:
                active_undone.add(int(ev["undo_of_event_index"]))

        reversible = {"put", "move", "resize", "rotate", "crop", "patch_data", "remove"}
        emitted: List[Dict[str, Any]] = []

        for idx in range(len(self._events) - 1, -1, -1):
            if len(emitted) >= count:
                break
            if idx in active_undone:
                continue
            ev = self._events[idx]
            if ev.get("is_undo") or ev.get("is_redo"):
                continue
            if ev.get("op") not in reversible:
                continue
            ev_actor = str(ev.get("made_by") or (ev.get("item") or {}).get("made_by") or "").strip()
            if ev_actor != target_actor:
                continue

            iid = str(ev.get("id") or (ev.get("item") or {}).get("id") or "")
            if not iid:
                continue
            prior = pre_states[idx]
            now = _now_iso()
            op = ev["op"]
            inv: Optional[Dict[str, Any]] = None

            if op == "put":
                if prior is None:
                    if iid not in self._items:
                        continue
                    inv = {
                        "op": "remove",
                        "id": iid,
                        "at": now,
                        "made_by": requested_by,
                        "undo_target_actor": target_actor,
                        "undo_of_event_index": idx,
                        "is_undo": True,
                    }
                else:
                    inv = {
                        "op": "put",
                        "id": iid,
                        "at": now,
                        "made_by": requested_by,
                        "item": prior,
                        "undo_target_actor": target_actor,
                        "undo_of_event_index": idx,
                        "is_undo": True,
                    }
            elif op == "remove" and prior is not None:
                inv = {
                    "op": "put",
                    "id": iid,
                    "at": now,
                    "made_by": requested_by,
                    "item": prior,
                    "undo_target_actor": target_actor,
                    "undo_of_event_index": idx,
                    "is_undo": True,
                }
            elif op == "move" and prior is not None and iid in self._items:
                inv = {
                    "op": "move",
                    "id": iid,
                    "x": float(prior["x"]),
                    "y": float(prior["y"]),
                    "at": now,
                    "made_by": requested_by,
                    "undo_target_actor": target_actor,
                    "undo_of_event_index": idx,
                    "is_undo": True,
                }
            elif op == "resize" and prior is not None and iid in self._items:
                inv = {
                    "op": "resize",
                    "id": iid,
                    "width": float(prior["width"]),
                    "height": float(prior["height"]),
                    "at": now,
                    "made_by": requested_by,
                    "undo_target_actor": target_actor,
                    "undo_of_event_index": idx,
                    "is_undo": True,
                }
            elif op == "rotate" and prior is not None and iid in self._items:
                inv = {
                    "op": "rotate",
                    "id": iid,
                    "rotation_deg": float(prior.get("rotation_deg", 0.0)),
                    "at": now,
                    "made_by": requested_by,
                    "undo_target_actor": target_actor,
                    "undo_of_event_index": idx,
                    "is_undo": True,
                }
            elif op == "crop" and prior is not None and iid in self._items:
                inv = {
                    "op": "crop",
                    "id": iid,
                    "crop": copy.deepcopy(prior.get("crop")),
                    "at": now,
                    "made_by": requested_by,
                    "undo_target_actor": target_actor,
                    "undo_of_event_index": idx,
                    "is_undo": True,
                }
            elif op == "patch_data" and prior is not None and iid in self._items:
                inv = {
                    "op": "patch_data",
                    "id": iid,
                    "data": copy.deepcopy(prior.get("data")),
                    "replace": True,
                    "at": now,
                    "made_by": requested_by,
                    "undo_target_actor": target_actor,
                    "undo_of_event_index": idx,
                    "is_undo": True,
                }

            if inv is not None:
                self._append_event(inv)
                self._apply_event(inv)
                active_undone.add(idx)
                emitted.append(copy.deepcopy(inv))

        return emitted

    def redo_by_actor(
        self,
        made_by: str,
        *,
        count: int = 1,
        actor: Optional[str] = None,
    ) -> List[Dict[str, Any]]:
        """Append-only actor-scoped redo (`ledger:item:052`).

        Re-applies up to ``count`` of ``made_by``'s most recently undone reversible
        operations without ever crossing into another actor's history. Invalidated
        if ``made_by`` performed a new forward operation after the undo.
        """
        target_actor = str(made_by or "").strip()
        if not target_actor or count <= 0:
            return []

        requested_by = str(actor or target_actor)
        reversible = {"put", "move", "resize", "rotate", "crop", "patch_data", "remove"}

        redone_undo_indices: set[int] = {
            int(ev["redo_of_undo_index"])
            for ev in self._events
            if isinstance(ev, dict) and ev.get("is_redo") and isinstance(ev.get("redo_of_undo_index"), int)
        }

        last_forward_idx = -1
        for idx, ev in enumerate(self._events):
            if ev.get("is_undo") or ev.get("is_redo"):
                continue
            if ev.get("op") not in reversible:
                continue
            ev_actor = str(ev.get("made_by") or (ev.get("item") or {}).get("made_by") or "").strip()
            if ev_actor == target_actor:
                last_forward_idx = idx

        emitted: List[Dict[str, Any]] = []
        for uidx in range(len(self._events) - 1, last_forward_idx, -1):
            if len(emitted) >= count:
                break
            if uidx in redone_undo_indices:
                continue
            uev = self._events[uidx]
            if not uev.get("is_undo"):
                continue
            if str(uev.get("undo_target_actor") or uev.get("made_by") or "").strip() != target_actor:
                continue
            orig_idx = uev.get("undo_of_event_index")
            if not isinstance(orig_idx, int) or orig_idx < 0 or orig_idx >= len(self._events):
                continue
            orig = self._events[orig_idx]
            op = orig.get("op")
            iid = str(orig.get("id") or (orig.get("item") or {}).get("id") or "")
            if not iid:
                continue
            now = _now_iso()
            fwd: Optional[Dict[str, Any]] = None
            if op == "put" and isinstance(orig.get("item"), dict):
                fwd = {
                    "op": "put",
                    "id": iid,
                    "at": now,
                    "made_by": requested_by,
                    "item": copy.deepcopy(orig["item"]),
                }
            elif op == "remove":
                fwd = {"op": "remove", "id": iid, "at": now, "made_by": requested_by}
            elif op == "move" and iid in self._items:
                fwd = {"op": "move", "id": iid, "x": float(orig["x"]), "y": float(orig["y"]), "at": now, "made_by": requested_by}
            elif op == "resize" and iid in self._items:
                fwd = {"op": "resize", "id": iid, "width": float(orig["width"]), "height": float(orig["height"]), "at": now, "made_by": requested_by}
            elif op == "rotate" and iid in self._items:
                fwd = {"op": "rotate", "id": iid, "rotation_deg": float(orig["rotation_deg"]), "at": now, "made_by": requested_by}
            elif op == "crop" and iid in self._items:
                fwd = {"op": "crop", "id": iid, "crop": copy.deepcopy(orig.get("crop")), "at": now, "made_by": requested_by}
            elif op == "patch_data" and iid in self._items:
                fwd = {"op": "patch_data", "id": iid, "data": copy.deepcopy(orig.get("data")), "at": now, "made_by": requested_by}

            if fwd is not None:
                fwd["is_redo"] = True
                fwd["redo_target_actor"] = target_actor
                fwd["redo_of_undo_index"] = uidx
                fwd["redo_of_event_index"] = orig_idx
                self._append_event(fwd)
                self._apply_event(fwd)
                redone_undo_indices.add(uidx)
                emitted.append(copy.deepcopy(fwd))

        return emitted

    def promote_to_task(
        self,
        item_id: str,
        *,
        made_by: str = "actor:local",
        title: Optional[str] = None,
        status: str = "To do",
        assignee: Optional[str] = None,
        priority: Optional[str] = None,
        due_at: Optional[str] = None,
        checklist: Optional[Sequence[Dict[str, Any]]] = None,
    ) -> Dict[str, Any]:
        """Turn any placed board item into a linked ``calendar-task`` item (`ledger:item:059`)."""
        source = self._items.get(item_id)
        if source is None:
            raise KeyError(f"board item not found: {item_id}")
        sdata = source.get("data") if isinstance(source.get("data"), dict) else {}
        task_title = str(title or source.get("title") or sdata.get("text") or f"Follow up: {source.get('kind')}")[:140]
        summary = str(sdata.get("text") or sdata.get("content") or sdata.get("summary") or sdata.get("url") or "")
        items_check = (
            [dict(c) for c in checklist]
            if isinstance(checklist, Sequence) and not isinstance(checklist, (str, bytes)) and len(checklist) > 0
            else [{"id": "step-1", "label": f"Review {task_title}", "done": False}]
        )
        task_item = self.put(
            kind="calendar-task",
            title=task_title,
            x=float(source.get("x", 120.0)) + float(source.get("width", 320.0)) + 28.0,
            y=float(source.get("y", 120.0)),
            layer_path=str(source.get("layer_path") or "/workspace/default"),
            made_by=str(made_by),
            reason=f"Promoted from {source.get('kind')} item {item_id}",
            data={
                "title": task_title,
                "status": str(status or "To do"),
                "assignee": str(assignee or made_by),
                "priority": str(priority or "normal"),
                "dueAt": due_at,
                "summary": summary,
                "checklist": items_check,
                "source_item_id": item_id,
                "source_kind": source.get("kind"),
                "source_made_by": source.get("made_by"),
            },
        )
        link = self.link_items(item_id, task_item["id"], label="promoted-to-task", made_by=str(made_by))
        if not source.get("locked") or source.get("locked_by") == made_by:
            self.patch_data(item_id, {"promoted_task_id": task_item["id"]}, made_by=str(made_by))
        return {
            "ok": True,
            "source_item_id": item_id,
            "task_item": task_item,
            "link": link,
        }

    def character_action(
        self,
        item_id: str,
        action: str,
        *,
        made_by: str = "actor:local",
        target_x: Optional[float] = None,
        target_y: Optional[float] = None,
        target_item_id: Optional[str] = None,
        expression: Optional[str] = None,
        speech: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Run a canonical actor-character verb (`walk`, `point`, `react`) (`ledger:item:022`)."""
        cur = self._assert_can_mutate(item_id, made_by)
        act = str(action or "").strip().lower()
        if act not in ("walk", "point", "react", "idle"):
            raise ValueError(f"unsupported character action: {act}")
        cur_data = copy.deepcopy(cur.get("data")) if isinstance(cur.get("data"), dict) else {}
        tx = float(target_x) if target_x is not None else None
        ty = float(target_y) if target_y is not None else None
        if target_item_id and target_item_id in self._items:
            tgt = self._items[target_item_id]
            tx = float(tgt.get("x", 0.0)) + float(tgt.get("width", 200.0)) / 2.0
            ty = float(tgt.get("y", 0.0)) + float(tgt.get("height", 120.0)) / 2.0

        patch: Dict[str, Any] = {
            "state": act,
            "last_action_at": _now_iso(),
            "last_action_by": str(made_by),
        }
        if act == "walk" and tx is not None and ty is not None:
            dx = tx - float(cur.get("x", 0.0))
            patch["facing"] = "left" if dx < 0 else "right"
            patch["walkTarget"] = {"x": tx, "y": ty}
            self.move(item_id, tx, ty, made_by=made_by, modality="character-walk")
        elif act == "point":
            cx = float(cur.get("x", 0.0)) + float(cur.get("width", 220.0)) / 2.0
            cy = float(cur.get("y", 0.0)) + float(cur.get("height", 220.0)) / 2.0
            if tx is not None and ty is not None:
                angle_deg = round(math.degrees(math.atan2(ty - cy, tx - cx)), 2)
                patch["pointTarget"] = {"x": tx, "y": ty, "itemId": target_item_id, "angleDeg": angle_deg}
                patch["facing"] = "left" if (tx - cx) < 0 else "right"
        if expression is not None:
            patch["expression"] = str(expression)
        elif act == "react" and not cur_data.get("expression"):
            patch["expression"] = "excited"
        if speech is not None:
            patch["speech"] = str(speech)
        return self.patch_data(item_id, patch, made_by=made_by)

    def create_layer_share_link(
        self,
        layer_path: str,
        *,
        made_by: str = "actor:local",
        permissions: str = "read",
        expires_at: Optional[str] = None,
        label: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Mint a single-layer scoped share token (`ledger:item:074`)."""
        lp = str(layer_path or "/workspace/default").strip()
        if not lp.startswith("/"):
            lp = f"/{lp}"
        token = f"sh_{uuid.uuid4().hex[:16]}"
        rec = {
            "token": token,
            "layer_path": lp,
            "made_by": str(made_by),
            "permissions": str(permissions or "read").strip().lower(),
            "label": str(label or f"Shared {lp}"),
            "created_at": _now_iso(),
            "expires_at": expires_at,
            "revoked": False,
        }
        event = {"op": "create_share_link", "share_link": rec, "at": rec["created_at"], "made_by": str(made_by)}
        self._append_event(event)
        self._apply_event(event)
        return copy.deepcopy(rec)

    def resolve_layer_share_link(self, token: str, *, now_iso: Optional[str] = None) -> Optional[Dict[str, Any]]:
        rec = self._share_links.get(str(token or "").strip())
        if rec is None or rec.get("revoked"):
            return None
        exp = rec.get("expires_at")
        if exp:
            check_now = now_iso or _now_iso()
            if str(check_now) > str(exp):
                return None
        return copy.deepcopy(rec)

    def revoke_layer_share_link(self, token: str, *, made_by: str = "actor:local") -> bool:
        tok = str(token or "").strip()
        rec = self._share_links.get(tok)
        if rec is None:
            return False
        if rec.get("made_by") and str(made_by) != str(rec["made_by"]) and str(made_by) != "actor:system":
            raise PermissionError(f"share link {tok} can only be revoked by its maker ({rec['made_by']})")
        event = {"op": "revoke_share_link", "token": tok, "at": _now_iso(), "made_by": str(made_by)}
        self._append_event(event)
        self._apply_event(event)
        return True

    def list_layer_share_links(self, *, layer_path: Optional[str] = None) -> List[Dict[str, Any]]:
        rows = list(self._share_links.values())
        if layer_path is not None:
            rows = [r for r in rows if r.get("layer_path") == layer_path]
        return copy.deepcopy(rows)

    def pin_reason(
        self,
        item_id: str,
        reason: str,
        *,
        made_by: str = "actor:local",
        action_id: Optional[str] = None,
        evidence: Optional[Sequence[str]] = None,
        reason_id: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Pin an actor's reason directly to an item/action (`ledger:use:082`)."""
        if item_id not in self._items:
            raise KeyError(f"board item not found: {item_id}")
        text = str(reason or "").strip()
        if not text:
            raise ValueError("reason text is required")
        now = _now_iso()
        rec: Dict[str, Any] = {
            "id": str(reason_id or _new_id("reason")),
            "item_id": str(item_id),
            "action_id": str(action_id) if action_id else None,
            "reason": text,
            "evidence": [str(e) for e in (evidence or []) if str(e).strip()],
            "made_by": str(made_by),
            "created_at": now,
        }
        event = {"op": "pin_reason", "id": item_id, "at": now, "made_by": str(made_by), "reason_record": rec}
        self._append_event(event)
        self._apply_event(event)
        return copy.deepcopy(rec)

    def list_reasons(self, item_id: str) -> List[Dict[str, Any]]:
        return copy.deepcopy(self._reasons.get(item_id, []))

    def all_reasons(self) -> Dict[str, List[Dict[str, Any]]]:
        return {iid: copy.deepcopy(rows) for iid, rows in self._reasons.items() if rows}

    def record_seen(
        self,
        item_id: str,
        actor_id: str,
        *,
        surface: str = "layer",
        at: Optional[str] = None,
    ) -> List[Dict[str, Any]]:
        """Record that an actor saw an item (`ledger:use:090`)."""
        if item_id not in self._items:
            raise KeyError(f"board item not found: {item_id}")
        who = str(actor_id or "").strip()
        if not who:
            raise ValueError("actor_id is required")
        ts = str(at or _now_iso())
        event = {
            "op": "record_seen",
            "item_id": str(item_id),
            "actor_id": who,
            "surface": str(surface or "layer"),
            "at": ts,
            "made_by": who,
        }
        self._append_event(event)
        self._apply_event(event)
        return self.list_seen(item_id)

    def list_seen(self, item_id: str) -> List[Dict[str, Any]]:
        return copy.deepcopy(list(self._seen.get(item_id, {}).values()))

    def active_privacy_masks(self, *, layer_path: Optional[str] = None) -> List[Dict[str, Any]]:
        """Return all active `privacy-mask` items (`ledger:use:089`)."""
        out: List[Dict[str, Any]] = []
        for item in self._items.values():
            if item.get("kind") != "privacy-mask":
                continue
            if layer_path is not None and item.get("layer_path") != layer_path:
                continue
            data = item.get("data") if isinstance(item.get("data"), dict) else {}
            if data.get("active", True) is False:
                continue
            out.append(copy.deepcopy(item))
        return out

    def check_point_masked(
        self,
        x: float,
        y: float,
        *,
        layer_path: Optional[str] = None,
        width: float = 0.0,
        height: float = 0.0,
    ) -> Optional[Dict[str, Any]]:
        """Return the matching `privacy-mask` item if `(x, y, width, height)` overlaps any active mask (`ledger:use:089`)."""
        ax1, ay1 = float(x), float(y)
        ax2, ay2 = ax1 + max(0.0, float(width)), ay1 + max(0.0, float(height))
        for mask in self.active_privacy_masks(layer_path=layer_path):
            mx1 = float(mask.get("x", 0.0))
            my1 = float(mask.get("y", 0.0))
            mx2 = mx1 + max(1.0, float(mask.get("width", 1.0)))
            my2 = my1 + max(1.0, float(mask.get("height", 1.0)))
            if ax1 <= mx2 and ax2 >= mx1 and ay1 <= my2 and ay2 >= my1:
                return mask
        return None

    def redact_items_for_viewer(
        self,
        items: Sequence[Dict[str, Any]],
        *,
        viewer_kind: str = "human",
    ) -> List[Dict[str, Any]]:
        """Redact items overlapping active `privacy-mask` regions when queried for AI layers (`ledger:use:089`)."""
        role = str(viewer_kind or "human").strip().lower()
        if role not in ("ai", "agent", "model"):
            return copy.deepcopy(list(items))
        out: List[Dict[str, Any]] = []
        for item in items:
            row = copy.deepcopy(item)
            if row.get("kind") == "privacy-mask":
                out.append(row)
                continue
            mask = self.check_point_masked(
                float(row.get("x", 0.0)),
                float(row.get("y", 0.0)),
                layer_path=row.get("layer_path"),
                width=float(row.get("width", 0.0)),
                height=float(row.get("height", 0.0)),
            )
            if mask is not None:
                row["title"] = "[MASKED PRIVATE AREA]"
                row["masked"] = True
                row["masked_by"] = mask["id"]
                row["data"] = {
                    "masked": True,
                    "mask_id": mask["id"],
                    "mask_label": str((mask.get("data") or {}).get("label") or mask.get("title") or "Private area"),
                }
            else:
                row["masked"] = False
            out.append(row)
        return out

    def list_created_on_date(
        self,
        date_iso: Optional[str] = None,
        *,
        layer_path: Optional[str] = None,
    ) -> List[Dict[str, Any]]:
        """Return all items created on a specific `YYYY-MM-DD` date (`ledger:use:098`)."""
        day = str(date_iso or _now_iso()[:10]).strip()[:10]
        rows: List[Dict[str, Any]] = []
        for item in self.list(layer_path=layer_path):
            created = str(item.get("created_at") or "")
            if created[:10] == day:
                rows.append(item)
        return rows

    def get(self, item_id: str) -> Optional[Dict[str, Any]]:
        item = self._items.get(item_id)
        return copy.deepcopy(item) if item is not None else None

    def list(
        self,
        *,
        layer_path: Optional[str] = None,
        kind: Optional[str] = None,
        media_ref: Optional[str] = None,
        media_time_ms: Optional[float] = None,
        only_media_pinned: bool = False,
    ) -> List[Dict[str, Any]]:
        rows = list(self._items.values())
        if layer_path is not None:
            rows = [r for r in rows if r.get("layer_path") == layer_path]
        if kind is not None:
            rows = [r for r in rows if r.get("kind") == kind]
        if media_ref is not None:
            filtered: List[Dict[str, Any]] = []
            for r in rows:
                ma = r.get("media_anchor")
                if isinstance(ma, dict):
                    if str(ma.get("media_ref") or "") != str(media_ref):
                        if only_media_pinned:
                            continue
                    elif media_time_ms is not None:
                        start = float(ma.get("time_ms", 0.0))
                        dur = max(0.0, float(ma.get("duration_ms", 3000.0)))
                        t = float(media_time_ms)
                        if t < start or t > start + dur:
                            continue
                elif only_media_pinned:
                    continue
                filtered.append(r)
            rows = filtered
        rows.sort(key=lambda r: (r.get("z_index", 0), r.get("id", "")))
        return copy.deepcopy(rows)

    def events(self) -> List[Dict[str, Any]]:
        return copy.deepcopy(self._events)
