"""Thin Python boundary for the native Rust `turn-router` (`do-work/rust/target/release`).

Loads DATA rules from `read-data/turn-routing.json` (single source of truth for addressing,
all-actor broadcast phrases, hand-out syntax, session-id keys, and fast-tier intent patterns)
and executes `<0.5 ms` N x N target resolution in compiled Rust via zero-fork ctypes FFI
(with CLI binary fallback).
"""

from __future__ import annotations

import ctypes
import json
import re
import subprocess
import sys
from pathlib import Path
from typing import Any

from .. import _runtime

_TOOL_ROOT = Path(__file__).resolve().parents[4]
_ROUTING_DATA_PATH = _TOOL_ROOT / "read-data" / "turn-routing.json"
_RUST_DIR = _TOOL_ROOT / "do-work" / "rust" / "target" / "release"
_LIB_EXT = {"darwin": "dylib", "win32": "dll"}.get(sys.platform, "so")
_LIB_PREFIX = "" if sys.platform == "win32" else "lib"
_RUST_BIN = _RUST_DIR / ("turn-router.exe" if sys.platform == "win32" else "turn-router")

_RUST_LIB: Any = None
_CFG_CACHE: tuple[float, dict[str, Any]] | None = None
_RE_CACHE: dict[tuple[str, ...], re.Pattern[str]] = {}


def load_routing_config(path: Path | None = None) -> dict[str, Any]:
    """Read `read-data/turn-routing.json` (cached by mtime so DATA edits apply live)."""
    global _CFG_CACHE
    target = Path(path) if path is not None else _ROUTING_DATA_PATH
    try:
        mtime = target.stat().st_mtime
    except OSError:
        return {}
    if path is None and _CFG_CACHE is not None and _CFG_CACHE[0] == mtime:
        return _CFG_CACHE[1]
    try:
        parsed = json.loads(target.read_text(encoding="utf-8"))
        data = parsed if isinstance(parsed, dict) else {}
    except (OSError, ValueError):
        data = {}
    if path is None:
        _CFG_CACHE = (mtime, data)
    return data


def resolve_turn_release_profile(
    *,
    surface: str | None = None,
    profile: str | None = None,
    overrides: dict[str, Any] | None = None,
    config: dict[str, Any] | None = None,
) -> tuple[str, dict[str, Any]]:
    """Resolve the active DATA Turn-Release Policy profile for VAD & turn-release timing."""
    cfg = config if isinstance(config, dict) else load_routing_config()
    tr = cfg.get("turn_release") if isinstance(cfg.get("turn_release"), dict) else {}
    profiles = tr.get("profiles") if isinstance(tr.get("profiles"), dict) else {}
    surface_map = tr.get("surface_profiles") if isinstance(tr.get("surface_profiles"), dict) else {}
    default_name = str(tr.get("default_profile") or "thoughtful").strip() or "thoughtful"

    def _lookup_ci(table: dict[str, Any], key: str | None) -> tuple[str, Any] | None:
        needle = str(key or "").strip()
        if not needle:
            return None
        if needle in table:
            return needle, table[needle]
        needle_cf = needle.casefold()
        for k, v in table.items():
            if str(k).casefold() == needle_cf:
                return str(k), v
        return None

    chosen_name = default_name
    chosen_body: dict[str, Any] | None = None

    if profile:
        hit = _lookup_ci(profiles, profile)
        if hit is not None and isinstance(hit[1], dict):
            chosen_name, chosen_body = hit[0], dict(hit[1])
        else:
            mapped = _lookup_ci(surface_map, profile)
            if mapped is not None:
                hit2 = _lookup_ci(profiles, str(mapped[1]))
                if hit2 is not None and isinstance(hit2[1], dict):
                    chosen_name, chosen_body = hit2[0], dict(hit2[1])
    elif surface:
        mapped = _lookup_ci(surface_map, surface)
        if mapped is not None:
            hit = _lookup_ci(profiles, str(mapped[1]))
            if hit is not None and isinstance(hit[1], dict):
                chosen_name, chosen_body = hit[0], dict(hit[1])
        if chosen_body is None:
            hit = _lookup_ci(profiles, surface)
            if hit is not None and isinstance(hit[1], dict):
                chosen_name, chosen_body = hit[0], dict(hit[1])

    if chosen_body is None:
        hit = _lookup_ci(profiles, default_name)
        if hit is not None and isinstance(hit[1], dict):
            chosen_name, chosen_body = hit[0], dict(hit[1])
        else:
            chosen_body = {
                "pause_budget_ms": 2400,
                "coalesce_grace_ms": 1300,
                "incomplete_hold_ms": 3200,
                "hesitation_bonus_ms": 900,
                "joined_fragment_bonus_ms": 700,
                "queued_chunk_hold_ms": 250,
                "vad_min_hangover_ms": 1350,
                "vad_noise_escape_ms": 1650,
                "smart_turn_ask_floor_ms": 450,
                "max_total_hold_ms": 8500,
            }

    if isinstance(overrides, dict):
        for k, v in overrides.items():
            if isinstance(k, str) and type(v) is int and v >= 0:
                chosen_body[k] = v

    return chosen_name, chosen_body


def session_id_keys() -> tuple[str, ...]:
    """Open DATA list of session-id env keys (merged from `turn-routing.json` + `wake.json` routes)."""
    seen: list[str] = []
    cfg = load_routing_config()
    for key in cfg.get("session_id_keys") or ():
        if isinstance(key, str) and key and key not in seen:
            seen.append(key)
    wake_mod = _runtime.get("wake_module")
    if wake_mod is not None and hasattr(wake_mod, "needs_keys"):
        try:
            for key in wake_mod.needs_keys():
                if isinstance(key, str) and key and key not in seen:
                    seen.append(key)
        except Exception:
            pass
    return tuple(seen) or ("CLAUDE_CODE_SESSION_ID", "T3CODE_THREAD_ID", "CODEX_SESSION_ID", "AGY_CONVERSATION_ID")


def compiled_union_pattern(patterns: list[str] | tuple[str, ...], *, flags: int = re.IGNORECASE) -> re.Pattern[str]:
    """Compile a DATA list of regex strings into one cached alternation pattern."""
    clean = tuple(str(p) for p in (patterns or ()) if isinstance(p, str) and p.strip())
    if not clean:
        return re.compile(r"(?!x)x")  # never matches
    key = (*clean, str(flags))
    cached = _RE_CACHE.get(key)
    if cached is not None:
        return cached
    joined = "(?:" + "|".join(f"(?:{p})" for p in clean) + ")"
    compiled = re.compile(joined, flags)
    _RE_CACHE[key] = compiled
    return compiled


def _load_rust_router():
    global _RUST_LIB
    if _RUST_LIB is not None:
        return _RUST_LIB if _RUST_LIB is not False else None
    lib_path = _RUST_DIR / f"{_LIB_PREFIX}turn_router.{_LIB_EXT}"
    if not lib_path.is_file():
        _RUST_LIB = False
        return None
    try:
        lib = ctypes.CDLL(str(lib_path))
        lib.turn_router_route_json.argtypes = [ctypes.c_char_p]
        lib.turn_router_route_json.restype = ctypes.c_void_p
        lib.turn_router_free_string.argtypes = [ctypes.c_void_p]
        lib.turn_router_free_string.restype = None
        _RUST_LIB = lib
        return lib
    except (OSError, AttributeError):
        _RUST_LIB = False
        return None


def route_turn(request: dict[str, Any], *, config: dict[str, Any] | None = None) -> dict[str, Any]:
    """Resolve N x N targets and AckMode via native Rust `turn-router`."""
    payload = dict(request)
    if "config" not in payload or not payload["config"]:
        payload["config"] = config if config is not None else load_routing_config()
    encoded = json.dumps(payload).encode("utf-8")

    lib = _load_rust_router()
    if lib is not None:
        ptr = lib.turn_router_route_json(encoded)
        if not ptr:
            raise RuntimeError("turn_router_route_json returned null")
        try:
            raw = ctypes.string_at(ptr).decode("utf-8")
        finally:
            lib.turn_router_free_string(ptr)
        parsed = json.loads(raw)
        if isinstance(parsed, dict) and "error" in parsed:
            raise ValueError(f"turn-router error: {parsed['error']}")
        return parsed

    if _RUST_BIN.is_file():
        ran = subprocess.run([str(_RUST_BIN), "route"], input=encoded, capture_output=True, check=True)
        return json.loads(ran.stdout.decode("utf-8"))

    raise RuntimeError(f"native Rust turn-router not built at {_RUST_DIR}; run cargo build --release")


def match_actor_undo_intent(
    text: str,
    actors: list[dict[str, Any]] | tuple[dict[str, Any], ...] | None = None,
    *,
    config: dict[str, Any] | None = None,
) -> dict[str, Any] | None:
    """Match DATA-driven voice actor-scoped undo intent (`ledger:item:096`).

    Matches phrases such as `"undo what Lisa did"` or `"revert Lisa's changes"`
    using `intent_patterns.actor_undo` from `read-data/turn-routing.json` and
    resolves `<Name>` against active actors (falling back to `actor:<name>`).
    """
    raw = str(text or "").strip()
    if not raw:
        return None
    cfg = config if isinstance(config, dict) else load_routing_config()
    intents = cfg.get("intent_patterns") if isinstance(cfg.get("intent_patterns"), dict) else {}
    patterns = intents.get("actor_undo")
    if not isinstance(patterns, list) or not patterns:
        return None

    for pat in patterns:
        if not isinstance(pat, str) or not pat.strip():
            continue
        m = re.search(pat, raw, flags=re.IGNORECASE)
        if not m:
            continue
        groups = m.groupdict()
        spoken_name = str(groups.get("name") or "").strip()
        if not spoken_name:
            continue
        count_raw = groups.get("count")
        count = max(1, int(count_raw)) if count_raw and str(count_raw).isdigit() else 1

        needle = spoken_name.casefold()
        matched_actor: dict[str, Any] | None = None
        resolved_actor_id = f"actor:{needle}"
        for entry in actors or ():
            if not isinstance(entry, dict):
                continue
            cand_id = str(entry.get("actor_id") or entry.get("id") or "").strip()
            cand_names = [
                str(entry.get("name") or "").strip(),
                str(entry.get("display_name") or "").strip(),
                cand_id,
                cand_id.split(":", 1)[-1] if ":" in cand_id else cand_id,
            ]
            if any(c.casefold() == needle for c in cand_names if c):
                matched_actor = dict(entry)
                if cand_id:
                    resolved_actor_id = cand_id
                break

        return {
            "intent": "actor_undo",
            "spoken_name": spoken_name,
            "actor_id": resolved_actor_id,
            "count": count,
            "matched_actor": matched_actor,
            "matched_text": m.group(0),
        }
    return None
