"""Unified Two-Way Live Actor Space.

ONE unified actor space — never a separate passive status list.

Every real running agent on this computer enters the exact same actor registry:
  1. Socket-connected `present` / MCP actors (e.g. a live agent on `op: "present"`)
  2. Running Antigravity subagents & sessions (`~/.t3/userdata/providers/antigravity/`)
  3. Active T3 Code threads (`~/.t3/userdata/threads/`)
  4. Active CLI/harness processes (`claude`, `codex`, `opencode`, `hermes`, `pi`,
     `cursor`, `agy`, `t3`, etc. — driven by canonical harness registry definitions)

Each actor carries real identity, real `provider`, `ephemeral` flag, `status`
(`working` | `idle` | `dissolving`), and native steering `transport`.

Ephemeral actors (spawned subagents / headless one-shot workers) glide into the
space while working, transition smoothly to `dissolving` when finished (exposing
`dissolving_progress` in `[0.0, 1.0]` over a short grace period for smooth UI
Bézier fade), and are cleanly removed once dissolved — while persistent sessions
stay parked as `idle`.

Two-way steering (`steer_actor` / `route_to_actor`) accepts `voice`, `text`, and
`gesture` modalities and routes directly via each actor's native transport:
  - Socket-connected `present` actors -> live queue / wake event on their socket
  - File/inbox-backed or CLI/T3/AGY actors -> HMAC-SHA256 signed steering
    envelope in `~/.local/share/actor-sessions/actor-inbox/<actor_id>.jsonl`
    (or caller-configured `inbox_dir`) AND/OR registered harness bridge hook.

Live discovery NEVER injects fake fixture actors.
"""

from __future__ import annotations

import ctypes
import dataclasses
import hashlib
import hmac
import json
import os
import re
import secrets
import shlex
import sqlite3
import subprocess
import sys
import time
import uuid
from collections.abc import Callable, Iterable
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

VALID_MODALITIES = frozenset({"voice", "text", "gesture"})
VALID_STATUSES = frozenset({"working", "idle", "dissolving"})

DEFAULT_ACTIVE_WINDOW_S = 180.0
DEFAULT_WORKING_WINDOW_S = 90.0
DEFAULT_PROCESS_WORKING_WINDOW_S = 300.0
DEFAULT_CPU_ACTIVE_PCT_THRESHOLD = 1.0
DEFAULT_DISSOLVE_GRACE_S = 3.0

_TOOL_ROOT = Path(__file__).resolve().parents[1]
_ACTIVITY_TRUTH_PATH = _TOOL_ROOT / "read-data" / "activity-truth.json"
_ACTIVITY_TRUTH_CACHE: tuple[float, dict[str, Any]] | None = None


def load_activity_truth_config(path: Path | None = None) -> dict[str, Any]:
    """Load DATA-driven activity truth thresholds from `read-data/activity-truth.json` (cached by mtime)."""
    global _ACTIVITY_TRUTH_CACHE
    target = Path(path) if path is not None else _ACTIVITY_TRUTH_PATH
    try:
        mtime = target.stat().st_mtime
    except OSError:
        return {
            "working_window_s": DEFAULT_PROCESS_WORKING_WINDOW_S,
            "cpu_active_pct_threshold": DEFAULT_CPU_ACTIVE_PCT_THRESHOLD,
            "exclude_idle_zombies_from_active_strip": True,
        }
    if path is None and _ACTIVITY_TRUTH_CACHE is not None and _ACTIVITY_TRUTH_CACHE[0] == mtime:
        return _ACTIVITY_TRUTH_CACHE[1]
    try:
        parsed = json.loads(target.read_text(encoding="utf-8"))
        data = parsed if isinstance(parsed, dict) else {}
    except (OSError, ValueError):
        data = {}
    if path is None:
        _ACTIVITY_TRUTH_CACHE = (mtime, data)
    return data
DEFAULT_INBOX_DIR = Path(
    os.environ.get("ACTOR_INBOX_DIR") or (Path.home() / ".local" / "share" / "actor-sessions" / "actor-inbox")
)
DEFAULT_SIGNING_KEY_PATH = Path(
    os.environ.get("ACTOR_SIGNING_KEY_PATH") or (Path.home() / ".local" / "share" / "actor-sessions" / "steering.key")
)

# Default harness catalog fallback used when canonical
# `tools/route-model-calls/read-data/agent-harnesses.json` is unavailable in an
# isolated checkout or CI container. When available (or via `harness_loader`),
# canonical harness definitions enrich/override this table automatically.
DEFAULT_HARNESS_SPECS: tuple[dict[str, Any], ...] = (
    {
        "id": "claude-code",
        "name": "Claude Code",
        "provider": "claude",
        "binaries": ["claude"],
        "ephemeral_flags": ["--print", "-p"],
        "session_flags": ["--resume", "--session-id"],
        "cwd_flags": ["--cwd", "--add-dir", "-C"],
    },
    {
        "id": "codex",
        "name": "Codex",
        "provider": "codex",
        "binaries": ["codex"],
        "ephemeral_flags": ["exec"],
        "session_flags": ["resume", "--session-id"],
        "cwd_flags": ["--cd", "-C"],
    },
    {
        "id": "antigravity",
        "name": "Antigravity",
        "provider": "antigravity",
        "binaries": ["agy"],
        "ephemeral_flags": ["--oneshot", "--print"],
        "session_flags": ["--conversation"],
        "cwd_flags": ["--add-dir", "--cwd"],
    },
    {
        "id": "t3-code",
        "name": "T3 Code",
        "provider": "t3-code",
        "binaries": ["t3", "t3-code"],
        "ephemeral_flags": [],
        "session_flags": ["--thread"],
        "cwd_flags": ["--project", "--cwd"],
    },
    {
        "id": "opencode",
        "name": "OpenCode",
        "provider": "opencode",
        "binaries": ["opencode"],
        "ephemeral_flags": ["run", "--print"],
        "session_flags": ["--session"],
        "cwd_flags": ["--cwd", "-C"],
    },
    {
        "id": "hermes",
        "name": "Hermes",
        "provider": "hermes",
        "binaries": ["hermes"],
        "ephemeral_flags": ["--oneshot", "run"],
        "session_flags": ["--session"],
        "cwd_flags": ["--cwd", "--dir"],
    },
    {
        "id": "pi",
        "name": "Pi",
        "provider": "pi",
        "binaries": ["pi", "pi-agent"],
        "ephemeral_flags": ["--print", "-p"],
        "session_flags": ["--session"],
        "cwd_flags": ["--cwd", "-C"],
    },
    {
        "id": "cursor",
        "name": "Cursor",
        "provider": "cursor",
        "binaries": ["cursor-agent", "cursor"],
        "ephemeral_flags": ["--print", "-p"],
        "session_flags": ["--resume", "--session"],
        "cwd_flags": ["--workspace", "--cwd"],
    },
    {
        "id": "aider",
        "name": "Aider",
        "provider": "aider",
        "binaries": ["aider"],
        "ephemeral_flags": ["--message", "-m"],
        "session_flags": [],
        "cwd_flags": [],
    },
    {
        "id": "goose",
        "name": "Goose",
        "provider": "goose",
        "binaries": ["goose"],
        "ephemeral_flags": ["run"],
        "session_flags": ["--name", "--session"],
        "cwd_flags": [],
    },
)

# Processes that are never agent workers themselves (prevent false positives when
# scanning command lines like `grep claude` or `pytest test_codex.py`).
_IGNORED_EXECUTABLES = frozenset(
    {
        "ps",
        "grep",
        "egrep",
        "fgrep",
        "rg",
        "pgrep",
        "pkill",
        "kill",
        "killall",
        "lsof",
        "awk",
        "sed",
        "tail",
        "head",
        "cat",
        "less",
        "vim",
        "nvim",
        "nano",
        "pytest",
    }
)

# Subcommands that launch long-lived transport/host daemons rather than an AI conversation.
_DAEMON_SUBCOMMANDS = frozenset(
    {
        "acp",
        "mcp",
        "mcp-server",
        "app-server",
        "serve",
        "server",
        "daemon",
        "lsp",
        "language-server",
        "proxy",
        "relay",
    }
)

_SUBAGENT_MARKERS = (
    "you are running as a subagent",
    "invoked by a caller agent",
    "sender=",
    "[message] timestamp=",
)

_SENDER_ID_RE = re.compile(r"\bsender=([0-9a-fA-F-]{8,64})\b")
_CREATED_SUBAGENT_RE = re.compile(r"Created the following subagent:\s*(\{.*?\})", re.DOTALL)

_PROVIDER_ALIASES: dict[str, str] = {
    "antigravity": "antigravity",
    "agy": "antigravity",
    "claude": "claude",
    "claude-code": "claude",
    "claude code": "claude",
    "claudeagent": "claude",
    "claude-agent": "claude",
    "claude_agent": "claude",
    "anthropic": "claude",
    "sonnet": "claude",
    "opus": "claude",
    "haiku": "claude",
    "codex": "codex",
    "openai": "openai",
    "chatgpt": "openai",
    "gpt": "openai",
    "t3": "t3-code",
    "t3-code": "t3-code",
    "t3 code": "t3-code",
    "t3code": "t3-code",
    "opencode": "opencode",
    "open-code": "opencode",
    "hermes": "hermes",
    "pi": "pi",
    "pi-agent": "pi",
    "cursor": "cursor",
    "cursor-agent": "cursor",
    "gemini": "gemini",
    "google": "gemini",
    "google-gemini": "gemini",
    "google gemini": "gemini",
    "aider": "aider",
    "goose": "goose",
    "windsurf": "windsurf",
    "zed": "zed",
    "ollama": "ollama",
    "mlx": "mlx",
    "openrouter": "openrouter",
    "deepseek": "deepseek",
    "groq": "groq",
}

# Multi-provider container harnesses (IDEs/thread hosts) that run arbitrary underlying models/providers.
# Their host id is kept in `harness_id`, NEVER allowed to override an actor's actual model/provider badge.
_HOST_HARNESS_PROVIDERS: frozenset[str] = frozenset({"t3-code"})

_WHERE_PROVIDER_KEYS: tuple[tuple[str, str, str], ...] = (
    ("AGY_CONVERSATION_ID", "antigravity", "antigravity"),
    ("CLAUDE_CODE_SESSION_ID", "claude", "claude-code"),
    ("CODEX_SESSION_ID", "codex", "codex"),
    ("T3CODE_THREAD_ID", "t3-code", "t3-code"),
)

_T3_STATE_PROVIDER_CACHE: dict[tuple[str, str], tuple[float, str | None]] = {}
_T3_STATE_PROVIDER_TTL_S = 5.0


def _default_t3_state_dbs() -> list[Path]:
    env = os.environ.get("ACTOR_T3_STATE_DBS")
    if env:
        return [Path(p).expanduser() for p in env.split(os.pathsep) if p.strip()]
    base = Path.home() / ".t3" / "userdata"
    return [base / "statev2.sqlite", base / "state.sqlite"]


def _is_specific_model_provider(provider: str | None) -> bool:
    return bool(provider and provider != "custom" and provider not in _HOST_HARNESS_PROVIDERS)


def _extract_provider_from_model_json(raw_json: Any) -> str | None:
    if not raw_json:
        return None
    data = raw_json
    if isinstance(raw_json, str):
        try:
            data = json.loads(raw_json)
        except ValueError:
            return None
    if not isinstance(data, dict):
        return None
    candidates: list[Any] = []
    ms = data.get("modelSelection") or data.get("model_selection")
    if isinstance(ms, dict):
        candidates.extend([ms.get("provider"), ms.get("instanceId"), ms.get("driver"), ms.get("model")])
    candidates.extend([data.get("provider"), data.get("defaultProvider"), data.get("driver"), data.get("model")])
    for cand in candidates:
        if isinstance(cand, str) and cand.strip():
            norm = normalize_provider(cand, default="")
            if _is_specific_model_provider(norm):
                return norm
    return None


def resolve_t3_thread_provider(
    thread_id: str | None,
    *,
    state_db_paths: Iterable[Path] | None = None,
    ttl_s: float = _T3_STATE_PROVIDER_TTL_S,
) -> str | None:
    """Read-only lookup of the actual model/provider running inside a T3 Code thread.

    Queries T3 Code's local SQLite projection tables (`statev2.sqlite` / `state.sqlite`)
    in read-only URI mode without blocking or mutating the database.
    """
    tid = str(thread_id or "").strip()
    if not tid:
        return None
    dbs = list(state_db_paths) if state_db_paths is not None else _default_t3_state_dbs()
    now_mono = time.monotonic()

    for db_path in dbs:
        path = Path(db_path).expanduser()
        if not path.is_file():
            continue
        cache_key = (str(path), tid)
        cached = _T3_STATE_PROVIDER_CACHE.get(cache_key)
        if cached is not None and (now_mono - cached[0]) < ttl_s:
            if cached[1] is not None:
                return cached[1]
            continue

        resolved: str | None = None
        con: sqlite3.Connection | None = None
        try:
            con = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=0.4)
            cur = con.cursor()
            tables = {
                str(r[0])
                for r in cur.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()
                if r and r[0]
            }

            if "orchestration_v2_projection_provider_threads" in tables:
                rows = cur.execute(
                    "SELECT provider, driver, payload_json FROM orchestration_v2_projection_provider_threads "
                    "WHERE thread_id = ? "
                    "ORDER BY (status = 'active') DESC, COALESCE(last_run_ordinal, -1) DESC, updated_at DESC LIMIT 3",
                    (tid,),
                ).fetchall()
                for prov_raw, drv_raw, pj in rows:
                    for cand in (prov_raw, drv_raw):
                        norm = normalize_provider(str(cand or ""), default="")
                        if _is_specific_model_provider(norm):
                            resolved = norm
                            break
                    if resolved is None:
                        resolved = _extract_provider_from_model_json(pj)
                    if resolved is not None:
                        break

            if resolved is None and "orchestration_v2_projection_threads" in tables:
                row = cur.execute(
                    "SELECT default_provider, payload_json FROM orchestration_v2_projection_threads "
                    "WHERE thread_id = ? LIMIT 1",
                    (tid,),
                ).fetchone()
                if row:
                    norm = normalize_provider(str(row[0] or ""), default="")
                    if _is_specific_model_provider(norm):
                        resolved = norm
                    else:
                        resolved = _extract_provider_from_model_json(row[1])

            if resolved is None and "projection_thread_sessions" in tables:
                row = cur.execute(
                    "SELECT provider_name FROM projection_thread_sessions "
                    "WHERE thread_id = ? ORDER BY updated_at DESC LIMIT 1",
                    (tid,),
                ).fetchone()
                if row:
                    norm = normalize_provider(str(row[0] or ""), default="")
                    if _is_specific_model_provider(norm):
                        resolved = norm

            if resolved is None and "projection_threads" in tables:
                row = cur.execute(
                    "SELECT model_selection_json FROM projection_threads WHERE thread_id = ? LIMIT 1",
                    (tid,),
                ).fetchone()
                if row:
                    resolved = _extract_provider_from_model_json(row[0])
        except sqlite3.Error:
            resolved = None
        finally:
            if con is not None:
                try:
                    con.close()
                except sqlite3.Error:
                    pass

        _T3_STATE_PROVIDER_CACHE[cache_key] = (now_mono, resolved)
        if resolved is not None:
            return resolved
    return None

_SAFE_FILENAME_RE = re.compile(r"[^A-Za-z0-9._:-]+")
_ANON_MCP_TRANSPORT_RE = re.compile(r"^mcp_[0-9a-f]{12,}$", re.IGNORECASE)
_ROLE_RE = re.compile(r"(?:^|[\n.;])\s*(?:role|agent)\s*[:=]\s*([^\n.;]{2,64})", re.IGNORECASE)
_TASK_BOLD_RE = re.compile(r"implementing\s+\*\*([^*\n]{2,80})\*\*", re.IGNORECASE)


def is_anonymous_mcp_transport(
    name: str | None,
    *,
    provider: str | None = None,
    working_on: str | None = None,
    label: str | None = None,
) -> bool:
    """True for unnamed internal `xdive.cli mcp` bridge sockets (`mcp_<hex>`) with no real agent identity."""
    clean_name = str(name or "").strip()
    if not _ANON_MCP_TRANSPORT_RE.match(clean_name):
        return False
    clean_label = str(label or "").strip()
    if clean_label and not _ANON_MCP_TRANSPORT_RE.match(clean_label):
        return False
    clean_prov = str(provider or "").strip().lower()
    if clean_prov and clean_prov != "custom":
        return False
    clean_work = str(working_on or "").strip()
    if clean_work and clean_work not in ("Connected live", "Listening live"):
        return False
    return True


def name_pattern(name: str) -> re.Pattern[str]:
    """Match an actor name across space/hyphen/underscore separators, never inside a longer word."""
    words = re.findall(r"[^\W_]+", name)
    return re.compile(r"(?<![^\W_])" + r"[\s\-_]*".join(map(re.escape, words)) + r"(?![^\W_])", re.IGNORECASE)


def normalize_provider(raw: str | None, *, default: str = "custom") -> str:
    """Normalize a harness/provider/client string into a canonical provider key."""
    if not raw or not isinstance(raw, str):
        return default
    cleaned = raw.strip().lower()
    if not cleaned:
        return default
    if cleaned in _PROVIDER_ALIASES:
        return _PROVIDER_ALIASES[cleaned]
    tokens = re.findall(r"[a-z0-9]+", cleaned)
    for token in tokens:
        if token in _PROVIDER_ALIASES:
            return _PROVIDER_ALIASES[token]
    return default


def safe_actor_filename(actor_id: str) -> str:
    """Turn an actor id into a safe single-component filename stem (no path traversal)."""
    stem = _SAFE_FILENAME_RE.sub("_", actor_id.strip()).strip("._")
    if not stem or stem in (".", ".."):
        stem = hashlib.sha256(actor_id.encode("utf-8")).hexdigest()[:16]
    return stem[:120]


def _iso_now(now_dt: Callable[[], datetime] | None = None) -> str:
    dt = now_dt() if now_dt is not None else datetime.now(timezone.utc)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.isoformat(timespec="seconds")


def _load_or_create_signing_key(path: Path) -> bytes:
    """Load or create a local 0600 HMAC signing key for actor-inbox envelopes."""
    if path.is_file():
        raw = path.read_bytes().strip()
        if len(raw) >= 16:
            return raw
    path.parent.mkdir(parents=True, exist_ok=True)
    key = secrets.token_hex(32).encode("ascii")
    tmp = path.with_suffix(path.suffix + f".{os.getpid()}.tmp")
    tmp.write_bytes(key)
    try:
        os.chmod(tmp, 0o600)
    except OSError:
        pass
    os.replace(tmp, path)
    return key


def sign_steering_envelope(envelope: dict[str, Any], key: bytes) -> str:
    """Compute canonical HMAC-SHA256 signature for a steering envelope."""
    body = {k: v for k, v in envelope.items() if k != "signature"}
    canonical = json.dumps(body, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    digest = hmac.new(key, canonical, hashlib.sha256).hexdigest()
    return f"hmac-sha256:{digest}"


def verify_steering_envelope(envelope: dict[str, Any], key: bytes) -> bool:
    """Verify a signed steering envelope's HMAC-SHA256 signature."""
    sig = envelope.get("signature")
    if not isinstance(sig, str) or not sig.startswith("hmac-sha256:"):
        return False
    expected = sign_steering_envelope(envelope, key)
    return hmac.compare_digest(sig, expected)


@dataclass(frozen=True)
class ProcessInfo:
    """Lightweight read-only snapshot of one local OS process."""

    pid: int
    ppid: int
    stat: str
    command: str
    cwd: str | None = None
    recent_activity_age_s: float | None = None
    cpu_pct: float | None = None
    etime_s: float | None = None
    tty: str | None = None
    on_call: bool = False
    pinned: bool = False


@dataclass
class LiveActor:
    """One real live actor in the unified actor space."""

    id: str
    name: str
    provider: str
    ephemeral: bool
    status: str = "working"  # "working" | "idle" | "dissolving"
    transport: str = "inbox"  # "socket" | "wake" | "inbox" | "harness"
    working_on: str | None = None
    voice: str | None = None
    speaking: bool = False
    on_call: bool = False
    source: str = "socket"  # "socket" | "antigravity" | "t3-code" | "process"
    session_id: str | None = None
    client_id: str | None = None
    pid: int | None = None
    cwd: str | None = None
    where: dict[str, str] = field(default_factory=dict)
    harness_id: str | None = None
    aliases: list[str] = field(default_factory=list)
    seen_at: float = 0.0
    dissolving_since: float | None = None
    dissolve_after_s: float = DEFAULT_DISSOLVE_GRACE_S
    explicit_name: bool = False
    subagent_role: str | None = None
    mtime: float = 0.0
    pinned: bool = False
    recent_activity_age_s: float | None = None
    is_idle_zombie: bool = False
    active_strip: bool = True

    def dissolving_progress(self, now: float | None = None) -> float:
        """Return 0.0..1.0 dissolve progress for smooth UI Bézier fade."""
        if self.status != "dissolving" or self.dissolving_since is None:
            return 0.0
        cur = time.monotonic() if now is None else now
        if self.dissolve_after_s <= 0:
            return 1.0
        elapsed = max(0.0, cur - self.dissolving_since)
        return min(1.0, elapsed / self.dissolve_after_s)

    def to_live_dict(self, now: float | None = None) -> dict[str, Any]:
        """Full unified live actor payload returned by `op: "actors_live"`."""
        return {
            "id": self.id,
            "name": self.name,
            "provider": self.provider,
            "ephemeral": self.ephemeral,
            "status": self.status,
            "transport": self.transport,
            "working_on": self.working_on,
            "voice": self.voice,
            "speaking": self.speaking,
            "on_call": self.on_call,
            "pinned": self.pinned,
            "recent_activity_age_s": (
                round(self.recent_activity_age_s, 3) if self.recent_activity_age_s is not None else None
            ),
            "is_idle_zombie": self.is_idle_zombie,
            "active_strip": self.active_strip,
            "source": self.source,
            "session_id": self.session_id,
            "client_id": self.client_id,
            "pid": self.pid,
            "cwd": self.cwd,
            "harness_id": self.harness_id,
            "dissolving_progress": round(self.dissolving_progress(now), 4),
        }

    def to_actor_seen(self) -> dict[str, Any]:
        """Wire shape compatible with `actors.updated` -> UI roster."""
        return {
            "id": self.id,
            "name": self.name,
            "voice": self.voice,
            "working_on": self.working_on,
            "speaking": self.speaking,
            "provider": self.provider,
            "on_call": self.on_call,
            "pinned": self.pinned,
            "is_idle_zombie": self.is_idle_zombie,
            "active_strip": self.active_strip,
        }

    def to_fan_row(self) -> dict[str, Any]:
        """Row shape compatible with fan-out routing."""
        return {
            "name": self.name,
            "chat": self.id,
            "session": self.session_id or self.id,
            "computer": "local",
            "model": None,
            "provider": self.provider,
            "voice": self.voice,
            "working_on": self.working_on,
            "last_active": None,
            "route": None,
            "route_where": dict(self.where) if self.where else None,
        }


_SIBLING_SEATS_MODULE: Any = None
_SIBLING_SEATS_LOADED = False


def _load_sibling_seats_module() -> Any:
    """Lazily load sibling `tools/give-each-ai-a-name-and-voice/do-work/seats.py` when present."""
    global _SIBLING_SEATS_MODULE, _SIBLING_SEATS_LOADED
    if _SIBLING_SEATS_LOADED:
        return _SIBLING_SEATS_MODULE
    _SIBLING_SEATS_LOADED = True
    try:
        import importlib.util

        tools_dir = Path(__file__).resolve().parents[2]
        candidate = tools_dir / "give-each-ai-a-name-and-voice" / "do-work" / "seats.py"
        if not candidate.is_file():
            return None
        spec = importlib.util.spec_from_file_location("_local_actors_sibling_seats", candidate)
        if spec is None or spec.loader is None:
            return None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _SIBLING_SEATS_MODULE = mod
        return mod
    except Exception:
        return None


def _unquote_arg(raw: Any) -> str:
    """Unwrap plain or JSON-quoted string tool arguments (e.g. '\"Role\"' -> 'Role')."""
    if not isinstance(raw, str):
        return ""
    text = raw.strip()
    if len(text) >= 2 and text[0] == '"' and text[-1] == '"':
        try:
            decoded = json.loads(text)
            if isinstance(decoded, str):
                text = decoded.strip()
        except ValueError:
            text = text[1:-1].strip()
    return " ".join(text.split())


def _compact_role(role: str, max_len: int = 34) -> str:
    clean = " ".join(str(role or "").split()).strip()
    if not clean:
        return ""
    if len(clean) <= max_len:
        return clean
    cut = clean[:max_len].rsplit(" ", 1)[0].strip(" ,:-–—&")
    return cut if len(cut) >= 6 else clean[:max_len].strip()


def _read_sibling_harnesses() -> list[dict[str, Any]]:
    """Read sibling `route-model-calls/read-data/agent-harnesses.json` when present."""
    try:
        tools_dir = Path(__file__).resolve().parents[2]
        candidate = tools_dir / "route-model-calls" / "read-data" / "agent-harnesses.json"
        if not candidate.is_file():
            return []
        raw = json.loads(candidate.read_text(encoding="utf-8"))
        items = raw.get("harnesses") if isinstance(raw, dict) else raw
        return [item for item in items if isinstance(item, dict)] if isinstance(items, list) else []
    except Exception:
        return []


def load_harness_catalog(
    *,
    probe_v80_7: bool = True,
    harness_loader: Callable[[], dict[str, Any] | list[dict[str, Any]]] | None = None,
) -> list[dict[str, Any]]:
    """Load harness definitions from a caller loader or sibling registry data merged with defaults."""
    by_id: dict[str, dict[str, Any]] = {spec["id"]: dict(spec) for spec in DEFAULT_HARNESS_SPECS}
    if probe_v80_7:
        try:
            if harness_loader is not None:
                raw = harness_loader()
                items = raw.get("harnesses") if isinstance(raw, dict) else raw
            else:
                items = _read_sibling_harnesses()
            for item in items or []:
                if not isinstance(item, dict) or not item.get("id"):
                    continue
                hid = str(item["id"]).strip().lower()
                existing = by_id.get(hid, {})
                binaries = item.get("binaries") or existing.get("binaries") or []
                if isinstance(binaries, str):
                    binaries = [binaries]
                by_id[hid] = {
                    **existing,
                    "id": hid,
                    "name": item.get("name") or existing.get("name") or hid,
                    "provider": normalize_provider(
                        item.get("provider") or existing.get("provider") or hid,
                        default=existing.get("provider") or "custom",
                    ),
                    "binaries": [str(b) for b in binaries if isinstance(b, str) and b.strip()],
                    "protocols": list(item.get("protocols") or existing.get("protocols") or []),
                    "ephemeral_flags": list(existing.get("ephemeral_flags") or []),
                    "session_flags": list(existing.get("session_flags") or []),
                    "cwd_flags": list(existing.get("cwd_flags") or []),
                }
        except Exception:
            pass
    return list(by_id.values())


# ------------------------------------------------------------------ Process Scanning


def _parse_ps_etime_seconds(raw: str) -> float | None:
    """Parse `ps` etime (`MM:SS`, `HH:MM:SS`, or `DD-HH:MM:SS`) into seconds."""
    text = str(raw or "").strip()
    if not text:
        return None
    days = 0
    if "-" in text:
        d_part, text = text.split("-", 1)
        try:
            days = int(d_part)
        except ValueError:
            return None
    parts = text.split(":")
    try:
        nums = [int(p) for p in parts]
    except ValueError:
        return None
    if len(nums) == 2:
        return float(days * 86400 + nums[0] * 60 + nums[1])
    if len(nums) == 3:
        return float(days * 86400 + nums[0] * 3600 + nums[1] * 60 + nums[2])
    return None


def _tty_activity_age_s(tty: str | None, wall_now: float) -> float | None:
    """Best-effort idle age of a controlling TTY device (`/dev/<tty>`)."""
    clean = str(tty or "").strip()
    if not clean or clean in ("??", "?", "-"):
        return None
    dev = Path("/dev") / clean
    try:
        st = dev.stat()
    except OSError:
        return None
    newest = max(st.st_mtime, st.st_atime)
    return max(0.0, wall_now - newest)


def default_process_scanner(*, timeout_s: float = 2.0) -> list[ProcessInfo]:
    """Read-only, non-blocking-bounded snapshot of running local processes via `ps`."""
    try:
        done = subprocess.run(
            ["ps", "-axo", "pid=,ppid=,pcpu=,etime=,tty=,stat=,command="],
            capture_output=True,
            text=True,
            timeout=timeout_s,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return []
    if done.returncode != 0:
        return []
    wall_now = time.time()
    truth_cfg = load_activity_truth_config()
    cpu_thresh = float(truth_cfg.get("cpu_active_pct_threshold", DEFAULT_CPU_ACTIVE_PCT_THRESHOLD))
    tty_age_cache: dict[str, float | None] = {}
    out: list[ProcessInfo] = []
    for line in done.stdout.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        parts = stripped.split(None, 6)
        if len(parts) < 7:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
            cpu_pct = float(parts[2])
        except ValueError:
            continue
        etime_raw, tty_raw, stat, command = parts[3], parts[4], parts[5], parts[6]
        if "Z" in stat:  # OS defunct zombie process
            continue
        etime_s = _parse_ps_etime_seconds(etime_raw)
        tty = None if tty_raw in ("??", "?", "-") else tty_raw
        if cpu_pct >= cpu_thresh:
            recent_age: float | None = 0.0
        else:
            tty_age: float | None = None
            if tty is not None:
                if tty not in tty_age_cache:
                    tty_age_cache[tty] = _tty_activity_age_s(tty, wall_now)
                tty_age = tty_age_cache[tty]
            if tty_age is not None and etime_s is not None:
                recent_age = min(tty_age, etime_s)
            elif tty_age is not None:
                recent_age = tty_age
            else:
                recent_age = etime_s
        out.append(
            ProcessInfo(
                pid=pid,
                ppid=ppid,
                stat=stat,
                command=command,
                recent_activity_age_s=recent_age,
                cpu_pct=cpu_pct,
                etime_s=etime_s,
                tty=tty,
            )
        )
    return out


def _read_process_cwd(pid: int, *, timeout_s: float = 1.0) -> str | None:
    """Best-effort read-only cwd lookup for a matched agent PID (macOS `lsof`)."""
    try:
        done = subprocess.run(
            ["lsof", "-a", "-d", "cwd", "-Fn", "-p", str(pid)],
            capture_output=True,
            text=True,
            timeout=timeout_s,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if done.returncode != 0:
        return None
    for line in done.stdout.splitlines():
        if line.startswith("n") and len(line) > 1:
            return line[1:].strip() or None
    return None


def _split_argv(command: str) -> list[str]:
    try:
        return shlex.split(command)
    except ValueError:
        return command.split()


def _extract_flag_value(tokens: list[str], flags: list[str]) -> str | None:
    for i, tok in enumerate(tokens):
        for flag in flags:
            if tok == flag and i + 1 < len(tokens):
                val = tokens[i + 1].strip()
                if val and not val.startswith("-"):
                    return val
            elif flag.startswith("--") and tok.startswith(flag + "="):
                val = tok.split("=", 1)[1].strip()
                if val:
                    return val
    return None


def _match_harness_binary(
    tokens: list[str],
    binary_map: dict[str, dict[str, Any]],
    ignored: frozenset[str] = _IGNORED_EXECUTABLES,
) -> tuple[dict[str, Any], int] | None:
    """Find a harness binary in argv tokens, handling direct executables and node/npx/env wrappers."""
    if not tokens:
        return None
    first_base = Path(tokens[0]).name.lower()
    if first_base in ignored:
        return None
    if first_base in binary_map:
        return binary_map[first_base], 0
    # Common JS/Python/env wrappers launching a CLI harness (e.g. `node /.../bin/claude ...`).
    if first_base in {"node", "nodejs", "bun", "deno", "npx", "env", "python", "python3"}:
        for idx in range(1, min(len(tokens), 4)):
            tok = tokens[idx]
            if tok.startswith("-"):
                continue
            base = Path(tok).name.lower()
            if base in ignored:
                return None
            if base in binary_map:
                return binary_map[base], idx
    return None


def _extract_process_task(tokens: list[str], bin_idx: int) -> str | None:
    """Extract a clean short task/prompt hint from CLI arguments, skipping flags and secrets."""
    rest = tokens[bin_idx + 1 :]
    skip_next = False
    candidates: list[str] = []
    for tok in rest:
        if skip_next:
            skip_next = False
            continue
        if tok in (
            "--cd",
            "-C",
            "--cwd",
            "--add-dir",
            "--project",
            "--resume",
            "--session",
            "--session-id",
            "--conversation",
            "--model",
            "-m",
            "--output-format",
            "--input-format",
        ):
            skip_next = True
            continue
        if tok.startswith("-"):
            continue
        if tok in ("exec", "resume", "run", "thread", "send", "start"):
            continue
        if any(tok.startswith(prefix) for prefix in ("sk-", "AIza", "ghp_", "xoxb-")):
            continue
        if "/" in tok and len(tok) > 40:
            continue
        candidates.append(tok)
    if not candidates:
        return None
    text = " ".join(candidates).strip()
    return text[:96] if text else None


def discover_process_actors(
    *,
    harness_catalog: list[dict[str, Any]],
    scanner: Callable[[], list[ProcessInfo]] = default_process_scanner,
    cwd_reader: Callable[[int], str | None] | None = None,
    clock: Callable[[], float] = time.monotonic,
    own_pid: int | None = None,
    extra_ignored_executables: Iterable[str] | None = None,
    working_window_s: float | None = None,
    cpu_active_pct_threshold: float | None = None,
    pinned_actor_ids: Iterable[str] | None = None,
    on_call_actor_ids: Iterable[str] | None = None,
    active_strip_only: bool = False,
) -> list[LiveActor]:
    """Discover currently running CLI/harness agent processes with strict DATA-driven activity truth."""
    truth_cfg = load_activity_truth_config()
    eff_window = float(
        working_window_s
        if working_window_s is not None
        else truth_cfg.get("working_window_s", DEFAULT_PROCESS_WORKING_WINDOW_S)
    )
    eff_cpu_thresh = float(
        cpu_active_pct_threshold
        if cpu_active_pct_threshold is not None
        else truth_cfg.get("cpu_active_pct_threshold", DEFAULT_CPU_ACTIVE_PCT_THRESHOLD)
    )
    my_pid = os.getpid() if own_pid is None else own_pid
    now = clock()
    scanned = list(scanner())

    rust_payload = {
        "processes": [
            {
                "pid": int(p.pid),
                "ppid": int(p.ppid),
                "stat": str(p.stat or ""),
                "command": str(p.command or ""),
                "cwd": p.cwd,
                "recent_activity_age_s": p.recent_activity_age_s,
                "cpu_pct": p.cpu_pct,
                "etime_s": p.etime_s,
                "tty": p.tty,
                "on_call": bool(p.on_call),
                "pinned": bool(p.pinned),
            }
            for p in scanned
        ],
        "harness_catalog": [
            {
                "id": str(spec.get("id") or ""),
                "name": spec.get("name"),
                "provider": spec.get("provider"),
                "binaries": list(spec.get("binaries") or []),
                "ephemeral_flags": list(spec.get("ephemeral_flags") or []),
                "session_flags": list(spec.get("session_flags") or []),
                "cwd_flags": list(spec.get("cwd_flags") or []),
            }
            for spec in harness_catalog
        ],
        "own_pid": int(my_pid),
        "extra_ignored_executables": [str(x) for x in (extra_ignored_executables or ()) if str(x).strip()],
        "mono_now": float(now),
        "working_window_s": eff_window,
        "cpu_active_pct_threshold": eff_cpu_thresh,
        "pinned_actor_ids": [str(x) for x in (pinned_actor_ids or ()) if str(x).strip()],
        "on_call_actor_ids": [str(x) for x in (on_call_actor_ids or ()) if str(x).strip()],
        "active_strip_only": bool(active_strip_only),
    }
    rust_res = _rust_actor_call(
        "actor_discovery_filter_processes_json",
        rust_payload,
        cli_subcmd="filter-procs",
    )
    if rust_res is not None and isinstance(rust_res.get("actors"), list):
        out: list[LiveActor] = []
        for row in rust_res["actors"]:
            if not isinstance(row, dict):
                continue
            cwd = row.get("cwd")
            pid_val = int(row["pid"]) if row.get("pid") is not None else None
            if cwd is None and cwd_reader is not None and pid_val is not None:
                cwd = cwd_reader(pid_val)
            out.append(
                LiveActor(
                    id=str(row["id"]),
                    name=str(row["name"]),
                    provider=str(row["provider"]),
                    ephemeral=bool(row["ephemeral"]),
                    status=str(row["status"]),
                    transport=str(row.get("transport") or "inbox"),
                    working_on=row.get("working_on"),
                    on_call=bool(row.get("on_call", False)),
                    pinned=bool(row.get("pinned", False)),
                    recent_activity_age_s=row.get("recent_activity_age_s"),
                    is_idle_zombie=bool(row.get("is_idle_zombie", False)),
                    active_strip=bool(row.get("active_strip", True)),
                    source=str(row.get("source") or "process"),
                    session_id=row.get("session_id"),
                    pid=pid_val,
                    cwd=cwd,
                    where=dict(row.get("where_map") or {}),
                    harness_id=row.get("harness_id"),
                    aliases=list(row.get("aliases") or []),
                    seen_at=float(row.get("seen_at", now)),
                )
            )
        return out

    binary_map: dict[str, dict[str, Any]] = {}
    for spec in harness_catalog:
        for binary in spec.get("binaries") or []:
            b = str(binary).strip().lower()
            if b:
                binary_map[b] = spec

    ignored = _IGNORED_EXECUTABLES
    if extra_ignored_executables:
        ignored = ignored | frozenset(str(x).strip().lower() for x in extra_ignored_executables if str(x).strip())

    pinned_set = {str(x).strip().lower() for x in (pinned_actor_ids or ()) if str(x).strip()}
    on_call_set = {str(x).strip().lower() for x in (on_call_actor_ids or ()) if str(x).strip()}

    actors: list[LiveActor] = []
    for proc in scanned:
        if proc.pid == my_pid or "Z" in (proc.stat or ""):
            continue
        if ".app/Contents/" in proc.command:
            continue
        tokens = _split_argv(proc.command)
        matched = _match_harness_binary(tokens, binary_map, ignored)
        if matched is None:
            continue
        spec, bin_idx = matched
        rest = tokens[bin_idx + 1 :]
        first_subcmd = next((tok.lower() for tok in rest if not tok.startswith("-")), None)
        if first_subcmd in _DAEMON_SUBCOMMANDS:
            continue
        if any(tok == "antigravity-acp" or tok.endswith("/antigravity-acp") for tok in rest):
            continue
        provider = normalize_provider(spec.get("provider") or spec.get("id"))
        harness_id = str(spec["id"])
        cwd = proc.cwd or _extract_flag_value(rest, list(spec.get("cwd_flags") or []))
        if cwd is None and cwd_reader is not None:
            cwd = cwd_reader(proc.pid)
        session_id = _extract_flag_value(rest, list(spec.get("session_flags") or []))
        ephemeral_flags = set(spec.get("ephemeral_flags") or [])
        ephemeral = any(tok in ephemeral_flags for tok in rest)

        project = Path(cwd.rstrip("/")).name if cwd else None
        display_base = str(spec.get("name") or harness_id)
        name = f"{display_base} · {project}" if project else display_base
        task_hint = _extract_process_task(tokens, bin_idx)
        working_on = task_hint or (f"Active in {project}" if project else f"Running {display_base}")

        where: dict[str, str] = {}
        if session_id:
            if harness_id == "claude-code":
                where["CLAUDE_CODE_SESSION_ID"] = session_id
            elif harness_id == "codex":
                where["CODEX_SESSION_ID"] = session_id
            elif harness_id == "antigravity":
                where["AGY_CONVERSATION_ID"] = session_id
            elif harness_id == "t3-code":
                where["T3CODE_THREAD_ID"] = session_id

        actor_id = f"proc:{provider}:{session_id}" if session_id else f"proc:{provider}:{proc.pid}"
        aliases = [display_base]
        if project:
            aliases.append(project)

        actor_id_lc = actor_id.lower()
        pid_str = str(proc.pid)
        sid_lc = session_id.lower() if session_id else ""
        is_on_call = bool(
            proc.on_call
            or actor_id_lc in on_call_set
            or pid_str in on_call_set
            or (sid_lc and sid_lc in on_call_set)
        )
        is_pinned = bool(
            proc.pinned
            or actor_id_lc in pinned_set
            or pid_str in pinned_set
            or (sid_lc and sid_lc in pinned_set)
        )
        if proc.recent_activity_age_s is not None:
            eff_age: float | None = max(0.0, float(proc.recent_activity_age_s))
        elif proc.cpu_pct is not None and float(proc.cpu_pct) >= eff_cpu_thresh:
            eff_age = 0.0
        elif proc.etime_s is not None:
            eff_age = max(0.0, float(proc.etime_s))
        else:
            eff_age = None

        recent_ok = eff_age is not None and eff_age <= eff_window
        in_active_strip = bool(is_on_call or recent_ok or is_pinned)
        is_idle_zombie = not in_active_strip
        status = "idle" if (is_idle_zombie and not ephemeral) else "working"
        if active_strip_only and not in_active_strip:
            continue

        actors.append(
            LiveActor(
                id=actor_id,
                name=name,
                provider=provider,
                ephemeral=ephemeral,
                status=status,
                transport="inbox",
                working_on=working_on,
                on_call=is_on_call,
                pinned=is_pinned,
                recent_activity_age_s=eff_age,
                is_idle_zombie=is_idle_zombie,
                active_strip=in_active_strip,
                source="process",
                session_id=session_id,
                pid=proc.pid,
                cwd=cwd,
                where=where,
                harness_id=harness_id,
                aliases=aliases,
                seen_at=now,
            )
        )
    return actors


# ------------------------------------------------------------------ Antigravity & T3 Discovery


def _read_jsonl_head(path: Path, max_lines: int = 8) -> list[dict[str, Any]]:
    rows: list[dict[str, Any]] = []
    try:
        with path.open("rb") as fh:
            for _ in range(max_lines):
                raw = fh.readline()
                if not raw:
                    break
                try:
                    parsed = json.loads(raw.decode("utf-8", "replace"))
                    if isinstance(parsed, dict):
                        rows.append(parsed)
                except ValueError:
                    continue
    except OSError:
        return []
    return rows


def _read_jsonl_tail(path: Path, max_bytes: int = 32768) -> list[dict[str, Any]]:
    rows: list[dict[str, Any]] = []
    try:
        size = path.stat().st_size
        with path.open("rb") as fh:
            fh.seek(max(0, size - max_bytes))
            chunk = fh.read().decode("utf-8", "replace").splitlines()
    except OSError:
        return []
    if size > max_bytes and chunk:
        chunk = chunk[1:]
    for raw in chunk:
        raw = raw.strip()
        if not raw:
            continue
        try:
            parsed = json.loads(raw)
            if isinstance(parsed, dict):
                rows.append(parsed)
        except ValueError:
            continue
    return rows


def _load_sidecar_meta(conv_dir: Path) -> dict[str, Any]:
    for filename in ("metadata.json", "session.json", "actor.json"):
        candidate = conv_dir / filename
        if candidate.is_file():
            try:
                parsed = json.loads(candidate.read_text(encoding="utf-8"))
                if isinstance(parsed, dict):
                    return parsed
            except (OSError, ValueError):
                continue
    return {}


def _infer_agy_identity(
    conv_id: str,
    meta: dict[str, Any],
    head: list[dict[str, Any]],
    tail: list[dict[str, Any]],
    parent_info: dict[str, Any] | None = None,
) -> tuple[str | None, bool, str | None, bool, str | None]:
    """Return `(name, ephemeral, working_on, explicit_name, subagent_role)` from metadata + transcript."""
    # 1. Ephemeral subagent detection
    ephemeral: bool
    if isinstance(meta.get("ephemeral"), bool):
        ephemeral = meta["ephemeral"]
    elif (
        meta.get("subagent") is True
        or meta.get("parent_id")
        or str(meta.get("kind") or "").lower() == "subagent"
        or (parent_info is not None and bool(parent_info.get("parent_id")))
    ):
        ephemeral = True
    else:
        head_blob = " ".join(str(r.get("content") or "") for r in head[:3]).lower()
        ephemeral = any(marker in head_blob for marker in _SUBAGENT_MARKERS)

    # 2. Name / Role extraction
    explicit_raw = meta.get("role") or meta.get("name") or meta.get("title")
    name: str | None = str(explicit_raw).strip() if isinstance(explicit_raw, str) and explicit_raw.strip() else None
    explicit_name = name is not None
    working_on: str | None = str(meta.get("working_on") or meta.get("task") or "").strip() or None
    parent_role = str((parent_info or {}).get("role") or "").strip() or None

    first_content = ""
    for row in head[:3]:
        c = row.get("content")
        if isinstance(c, str) and c.strip():
            first_content = c
            break

    if name is None and first_content:
        if m := _TASK_BOLD_RE.search(first_content):
            task_label = " ".join(m.group(1).split())
            short_title = task_label.split(":", 1)[0].strip() if ":" in task_label else task_label[:36]
            name = short_title or task_label[:36]
            explicit_name = True
            if working_on is None:
                working_on = task_label[:96]
        elif m := _ROLE_RE.search(first_content):
            name = " ".join(m.group(1).split())[:48]
            explicit_name = True

    # 3. Working-on summary from tail
    if working_on is None:
        for row in reversed(tail):
            tool_calls = row.get("tool_calls")
            if isinstance(tool_calls, list) and tool_calls:
                last_tc = tool_calls[-1]
                if isinstance(last_tc, dict):
                    args = last_tc.get("args") or {}
                    summary = args.get("toolSummary") if isinstance(args, dict) else None
                    if isinstance(summary, str) and summary.strip():
                        working_on = _unquote_arg(summary)[:96]
                        break
                    tname = last_tc.get("name")
                    if isinstance(tname, str) and tname.strip():
                        working_on = f"Running {tname.strip()}"[:96]
                        break
            thinking = row.get("thinking")
            if isinstance(thinking, str) and thinking.strip():
                working_on = " ".join(thinking.split())[:96]
                break

    if working_on is None and parent_role:
        working_on = parent_role[:96]

    return name, ephemeral, working_on, explicit_name, parent_role


def _infer_agy_status(
    meta: dict[str, Any],
    tail: list[dict[str, Any]],
    age_s: float,
    working_window_s: float,
) -> str:
    """Return `'working'` or `'idle'` for an Antigravity conversation."""
    meta_status = str(meta.get("status") or "").strip().lower()
    if meta_status in ("working", "running", "active", "in_progress"):
        return "working"
    if meta_status in ("done", "completed", "finished", "idle", "stopped"):
        return "idle"

    if not tail:
        return "working" if age_s <= working_window_s else "idle"

    last = tail[-1]
    last_status = str(last.get("status") or "").upper()
    last_type = str(last.get("type") or "").upper()
    if last_status == "RUNNING":
        return "working"

    tool_calls = last.get("tool_calls")
    if last_type == "PLANNER_RESPONSE" and last_status == "DONE":
        if isinstance(tool_calls, list) and tool_calls:
            # Subagent calling send_message as its final step is finished.
            tool_names = {str(tc.get("name") or "") for tc in tool_calls if isinstance(tc, dict)}
            if tool_names == {"send_message"}:
                return "idle"
            return "working" if age_s <= working_window_s else "idle"
        return "idle"

    # Real Antigravity tool results use type `GENERIC` (and user prompts use `USER_INPUT`).
    # Keep running subagents `"working"` while they process tool outputs between planner turns,
    # unless the immediately preceding planner turn already finished with `send_message`.
    if last_type in ("SYSTEM_MESSAGE", "USER_MESSAGE", "USER_INPUT", "TOOL_RESULT", "GENERIC"):
        if last_type in ("GENERIC", "TOOL_RESULT"):
            for prev in reversed(tail[:-1]):
                if str(prev.get("type") or "").upper() == "PLANNER_RESPONSE":
                    prev_tcs = prev.get("tool_calls")
                    if isinstance(prev_tcs, list) and prev_tcs:
                        prev_names = {str(tc.get("name") or "") for tc in prev_tcs if isinstance(tc, dict)}
                        if prev_names == {"send_message"}:
                            return "idle"
                    break
        if age_s <= working_window_s:
            return "working"
    return "idle"


def _extract_parent_subagent_map(
    parent_conv_id: str,
    transcript: Path,
    *,
    max_bytes: int = 1_048_576,
) -> dict[str, dict[str, Any]]:
    """Pair parent `invoke_subagent` calls (Role) with subsequent `Created the following subagent` results."""
    rust_map = _rust_actor_call(
        "actor_discovery_extract_parent_map_json",
        {
            "parent_conv_id": str(parent_conv_id),
            "transcript_path": str(transcript),
            "max_bytes": int(max_bytes),
        },
    )
    if rust_map is not None:
        return {
            str(k): dict(v)
            for k, v in rust_map.items()
            if isinstance(k, str) and isinstance(v, dict)
        }
    rows = _read_jsonl_tail(transcript, max_bytes=max_bytes)
    pending_roles: list[str] = []
    mapping: dict[str, dict[str, Any]] = {}
    for row in rows:
        rtype = str(row.get("type") or "").upper()
        tool_calls = row.get("tool_calls")
        if rtype == "PLANNER_RESPONSE" and isinstance(tool_calls, list):
            for tc in tool_calls:
                if isinstance(tc, dict) and tc.get("name") == "invoke_subagent":
                    args = tc.get("args") or {}
                    role = _unquote_arg(args.get("Role")) if isinstance(args, dict) else ""
                    pending_roles.append(role)
        elif rtype in ("GENERIC", "TOOL_RESULT"):
            content = row.get("content")
            if not isinstance(content, str) or "Created the following subagent:" not in content:
                continue
            m = _CREATED_SUBAGENT_RE.search(content)
            if not m:
                continue
            try:
                payload = json.loads(m.group(1))
            except ValueError:
                continue
            if not isinstance(payload, dict):
                continue
            child_id = str(payload.get("conversationId") or "").strip()
            if not child_id:
                continue
            role = pending_roles.pop(0) if pending_roles else ""
            cwd: str | None = None
            uris = payload.get("workspaceUris")
            if isinstance(uris, list) and uris and isinstance(uris[0], str):
                first_uri = uris[0].strip()
                if first_uri.startswith("file://"):
                    cwd = first_uri[len("file://") :]
            mapping[child_id] = {
                "parent_id": parent_conv_id,
                "role": role,
                "cwd": cwd,
            }
    return mapping


def _iter_antigravity_conversations(roots: list[Path]) -> list[tuple[str, Path, Path]]:
    """Yield `(conversation_id, conv_dir, transcript_path)` across Antigravity roots."""
    found: list[tuple[str, Path, Path]] = []
    seen_dirs: set[Path] = set()
    for root in roots:
        if not root.is_dir():
            continue
        # Real Antigravity layout: <root>/<account_hash>/antigravity-acp/brain/<conv_id>/.system_generated/logs/transcript.jsonl
        patterns = (
            "*/antigravity-acp/brain/*/.system_generated/logs/transcript.jsonl",
            "brain/*/.system_generated/logs/transcript.jsonl",
            "*/.system_generated/logs/transcript.jsonl",
            "*/transcript.jsonl",
        )
        for pattern in patterns:
            for transcript in root.glob(pattern):
                if not transcript.is_file():
                    continue
                if transcript.parent.name == "logs" and transcript.parent.parent.name == ".system_generated":
                    conv_dir = transcript.parent.parent.parent
                else:
                    conv_dir = transcript.parent
                resolved = conv_dir.resolve()
                if resolved in seen_dirs:
                    continue
                seen_dirs.add(resolved)
                found.append((conv_dir.name, conv_dir, transcript))
    return found


_RUST_ACTOR_DIR = Path(__file__).resolve().parent / "rust" / "target" / "release"
_RUST_LIB_EXT = {"darwin": "dylib", "win32": "dll"}.get(sys.platform, "so")
_RUST_LIB_PREFIX = "" if sys.platform == "win32" else "lib"
_RUST_ACTOR_BIN = _RUST_ACTOR_DIR / ("actor-discovery.exe" if sys.platform == "win32" else "actor-discovery")
_RUST_ACTOR_LIB: Any = None


def _load_rust_actor_discovery():
    global _RUST_ACTOR_LIB
    if _RUST_ACTOR_LIB is not None:
        return _RUST_ACTOR_LIB if _RUST_ACTOR_LIB is not False else None
    lib_path = _RUST_ACTOR_DIR / f"{_RUST_LIB_PREFIX}actor_discovery.{_RUST_LIB_EXT}"
    if not lib_path.is_file():
        _RUST_ACTOR_LIB = False
        return None
    try:
        lib = ctypes.CDLL(str(lib_path))
        for fn in (
            "actor_discovery_discover_antigravity_json",
            "actor_discovery_extract_parent_map_json",
            "actor_discovery_filter_processes_json",
        ):
            sym = getattr(lib, fn)
            sym.argtypes = [ctypes.c_char_p]
            sym.restype = ctypes.c_void_p
        lib.actor_discovery_free_string.argtypes = [ctypes.c_void_p]
        lib.actor_discovery_free_string.restype = None
        _RUST_ACTOR_LIB = lib
        return lib
    except (OSError, AttributeError):
        _RUST_ACTOR_LIB = False
        return None


def _rust_actor_call(fn_name: str, payload: dict[str, Any], *, cli_subcmd: str | None = None) -> dict[str, Any] | None:
    lib = _load_rust_actor_discovery()
    if lib is not None:
        encoded = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        ptr = getattr(lib, fn_name)(encoded)
        if not ptr:
            return None
        try:
            raw = ctypes.string_at(ptr).decode("utf-8")
        finally:
            lib.actor_discovery_free_string(ptr)
        parsed = json.loads(raw)
        if isinstance(parsed, dict) and "error" not in parsed:
            return parsed
        return None
    if cli_subcmd and _RUST_ACTOR_BIN.is_file():
        try:
            encoded = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            ran = subprocess.run([str(_RUST_ACTOR_BIN), cli_subcmd], input=encoded, capture_output=True, check=True)
            parsed = json.loads(ran.stdout.decode("utf-8"))
            if isinstance(parsed, dict) and "error" not in parsed:
                return parsed
        except Exception:
            return None
    return None


def discover_antigravity_actors(
    *,
    roots: list[Path],
    wall_clock: Callable[[], float] = time.time,
    clock: Callable[[], float] = time.monotonic,
    active_window_s: float = DEFAULT_ACTIVE_WINDOW_S,
    working_window_s: float = DEFAULT_WORKING_WINDOW_S,
) -> list[LiveActor]:
    """Read-only discovery of active Antigravity subagents & persistent sessions."""
    wall_now = wall_clock()
    mono_now = clock()

    rust_res = _rust_actor_call(
        "actor_discovery_discover_antigravity_json",
        {
            "roots": [str(p) for p in roots],
            "wall_now": float(wall_now),
            "mono_now": float(mono_now),
            "active_window_s": float(active_window_s),
            "working_window_s": float(working_window_s),
            "parent_tail_bytes": 1_048_576,
        },
        cli_subcmd="discover-agy",
    )
    if rust_res is not None and isinstance(rust_res.get("actors"), list):
        out: list[LiveActor] = []
        for row in rust_res["actors"]:
            if not isinstance(row, dict):
                continue
            out.append(
                LiveActor(
                    id=str(row["id"]),
                    name=str(row["name"]),
                    provider=str(row["provider"]),
                    ephemeral=bool(row["ephemeral"]),
                    status=str(row["status"]),
                    transport=str(row.get("transport") or "inbox"),
                    working_on=row.get("working_on"),
                    source=str(row.get("source") or "antigravity"),
                    session_id=row.get("session_id"),
                    cwd=row.get("cwd"),
                    where=dict(row.get("where_map") or {}),
                    harness_id=row.get("harness_id") or "antigravity",
                    aliases=list(row.get("aliases") or []),
                    seen_at=float(row.get("seen_at", mono_now)),
                    explicit_name=bool(row.get("explicit_name", False)),
                    subagent_role=row.get("subagent_role"),
                    mtime=float(row.get("mtime", 0.0)),
                )
            )
        return out

    all_convs = _iter_antigravity_conversations(roots)
    by_conv_id: dict[str, tuple[Path, Path]] = {cid: (cdir, tr) for cid, cdir, tr in all_convs}

    active_convs: list[tuple[float, str, Path, Path, float, dict[str, Any], list[dict[str, Any]], list[dict[str, Any]]]] = []
    parent_ids_to_scan: set[str] = set()

    for conv_id, conv_dir, transcript in all_convs:
        try:
            mtime = transcript.stat().st_mtime
        except OSError:
            continue
        age_s = max(0.0, wall_now - mtime)
        meta = _load_sidecar_meta(conv_dir)
        meta_status = str(meta.get("status") or "").strip().lower()
        if age_s > active_window_s and meta_status not in ("working", "running", "active"):
            continue
        head = _read_jsonl_head(transcript)
        tail = _read_jsonl_tail(transcript)
        active_convs.append((mtime, conv_id, conv_dir, transcript, age_s, meta, head, tail))

        # Check if this conversation is a child referencing a parent via `sender=<parent_id>`
        head_blob = " ".join(str(r.get("content") or "") for r in head[:2])
        if m := _SENDER_ID_RE.search(head_blob):
            parent_ids_to_scan.add(m.group(1))
        if not any(marker in head_blob.lower() for marker in _SUBAGENT_MARKERS):
            parent_ids_to_scan.add(conv_id)

    # Extract parent `invoke_subagent` Role & workspace mappings for active subagents
    subagent_roles: dict[str, dict[str, Any]] = {}
    for parent_id in parent_ids_to_scan:
        pair = by_conv_id.get(parent_id)
        if pair is None:
            continue
        _, parent_transcript = pair
        extracted = _extract_parent_subagent_map(parent_id, parent_transcript)
        if extracted:
            subagent_roles.update(extracted)

    # Sort newest first so the most recently active persistent session deduplicates cleanly against socket parent
    active_convs.sort(key=lambda item: item[0], reverse=True)

    actors: list[LiveActor] = []
    for mtime, conv_id, conv_dir, _transcript, age_s, meta, head, tail in active_convs:
        parent_info = subagent_roles.get(conv_id)
        name, ephemeral, working_on, explicit_name, subagent_role = _infer_agy_identity(
            conv_id, meta, head, tail, parent_info=parent_info
        )
        status = _infer_agy_status(meta, tail, age_s, working_window_s)
        provider = normalize_provider(meta.get("provider"), default="antigravity")
        cwd = str(meta["cwd"]) if isinstance(meta.get("cwd"), str) else (parent_info or {}).get("cwd")
        aliases = [conv_id[:8]]
        if subagent_role and subagent_role not in aliases:
            aliases.append(subagent_role)
        actors.append(
            LiveActor(
                id=f"agy:{conv_id}",
                name=name or f"Antigravity · {conv_id[:8]}",
                provider=provider,
                ephemeral=ephemeral,
                status=status,
                transport="inbox",
                working_on=working_on,
                source="antigravity",
                session_id=conv_id,
                cwd=cwd,
                where={"AGY_CONVERSATION_ID": conv_id},
                harness_id="antigravity",
                aliases=aliases,
                seen_at=mono_now,
                explicit_name=explicit_name,
                subagent_role=subagent_role,
                mtime=mtime,
            )
        )
    return actors


def discover_t3_threads(
    *,
    roots: list[Path],
    wall_clock: Callable[[], float] = time.time,
    clock: Callable[[], float] = time.monotonic,
    active_window_s: float = DEFAULT_ACTIVE_WINDOW_S,
    t3_thread_provider_resolver: Callable[[str], str | None] | None = None,
) -> list[LiveActor]:
    """Read-only discovery of active T3 Code threads."""
    wall_now = wall_clock()
    mono_now = clock()
    actors: list[LiveActor] = []
    for root in roots:
        if not root.is_dir():
            continue
        for path in sorted(root.glob("*.json")):
            try:
                mtime = path.stat().st_mtime
                if max(0.0, wall_now - mtime) > active_window_s:
                    continue
                data = json.loads(path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                continue
            rows = data if isinstance(data, list) else [data]
            for row in rows:
                if not isinstance(row, dict):
                    continue
                tid = str(row.get("thread_id") or row.get("id") or path.stem).strip()
                if not tid:
                    continue
                raw_status = str(row.get("status") or "idle").strip().lower()
                status = "working" if raw_status in ("working", "running", "active", "busy") else "idle"
                name = str(row.get("name") or row.get("title") or f"T3 Thread · {tid[:8]}").strip()
                provider = normalize_provider(row.get("provider"), default="")
                if not _is_specific_model_provider(provider):
                    for field_key in ("model_provider", "driver", "model"):
                        cand = normalize_provider(row.get(field_key), default="")
                        if _is_specific_model_provider(cand):
                            provider = cand
                            break
                if not _is_specific_model_provider(provider) and t3_thread_provider_resolver is not None:
                    resolved = t3_thread_provider_resolver(tid)
                    if _is_specific_model_provider(resolved):
                        provider = resolved  # type: ignore[assignment]
                if not provider:
                    provider = "t3-code"
                actors.append(
                    LiveActor(
                        id=f"t3:{tid}",
                        name=name,
                        provider=provider,
                        ephemeral=bool(row.get("ephemeral", False)),
                        status=status,
                        transport="inbox",
                        working_on=str(row.get("working_on") or "").strip() or None,
                        source="t3-code",
                        session_id=tid,
                        cwd=str(row["cwd"]) if isinstance(row.get("cwd"), str) else None,
                        where={"T3CODE_THREAD_ID": tid},
                        harness_id="t3-code",
                        aliases=[tid[:8]],
                        seen_at=mono_now,
                    )
                )
    return actors


# ------------------------------------------------------------------ Socket-Present Discovery


def _session_id_from_where(where: dict[str, str]) -> str | None:
    for key, _, _ in _WHERE_PROVIDER_KEYS:
        if where.get(key):
            return where[key]
    return None


def _provider_from_listener(
    listener: Any,
    *,
    seat: dict[str, Any] | None = None,
    t3_thread_provider_resolver: Callable[[str], str | None] | None = None,
) -> tuple[str, str | None]:
    host_harness: str | None = None
    where = listener.where if isinstance(getattr(listener, "where", None), dict) else {}
    if where.get("T3CODE_THREAD_ID"):
        host_harness = "t3-code"

    # 1. Explicit non-host provider always wins.
    explicit = getattr(listener, "provider", None)
    if explicit:
        prov = normalize_provider(explicit)
        if _is_specific_model_provider(prov):
            return prov, host_harness or _harness_for_provider(prov)
        if prov in _HOST_HARNESS_PROVIDERS and host_harness is None:
            host_harness = prov

    # 2. Specific non-host session environment keys (AGY_CONVERSATION_ID, CLAUDE_CODE_SESSION_ID, CODEX_SESSION_ID).
    for key, prov, hid in _WHERE_PROVIDER_KEYS:
        if prov in _HOST_HARNESS_PROVIDERS:
            continue
        if where.get(key):
            return prov, host_harness or hid

    # 3. MCP clientInfo / listener.kind (e.g. "codex-mcp-client", "claude-code", "antigravity", "gemini").
    if listener.kind:
        prov = normalize_provider(listener.kind, default="")
        if _is_specific_model_provider(prov):
            return prov, host_harness or _harness_for_provider(prov)
        if prov in _HOST_HARNESS_PROVIDERS and host_harness is None:
            host_harness = prov

    # 4. Persisted seat provider metadata when non-host.
    if isinstance(seat, dict) and seat.get("provider"):
        prov = normalize_provider(str(seat["provider"]), default="")
        if _is_specific_model_provider(prov):
            return prov, host_harness or _harness_for_provider(prov)

    # 5. Live T3 Code thread projection lookup (`statev2.sqlite` / `state.sqlite`) so threads running
    #    Gemini/Antigravity, Codex, or Claude inside T3 Code show their real model/provider badge.
    t3_thread_id = where.get("T3CODE_THREAD_ID")
    if t3_thread_id and t3_thread_provider_resolver is not None:
        resolved = t3_thread_provider_resolver(str(t3_thread_id))
        if _is_specific_model_provider(resolved):
            assert resolved is not None
            return resolved, host_harness or "t3-code"

    # 6. Actor display name token fallback.
    if listener.name:
        if listener.name.strip().lower() == "neon":
            return "antigravity", host_harness or "antigravity"
        prov = normalize_provider(listener.name, default="")
        if _is_specific_model_provider(prov):
            return prov, host_harness or _harness_for_provider(prov)

    if host_harness:
        return host_harness, host_harness
    return "custom", None


def _harness_for_provider(provider: str) -> str | None:
    return {
        "antigravity": "antigravity",
        "gemini": "antigravity",
        "claude": "claude-code",
        "codex": "codex",
        "openai": "codex",
        "t3-code": "t3-code",
        "opencode": "opencode",
        "hermes": "hermes",
        "pi": "pi",
        "cursor": "cursor",
        "aider": "aider",
        "goose": "goose",
    }.get(provider)


def discover_socket_actors(
    *,
    hearing: Any,
    active_wakes: set[str] | None = None,
    is_busy: Callable[[str], bool] | None = None,
    clock: Callable[[], float] = time.monotonic,
    t3_thread_provider_resolver: Callable[[str], str | None] | None = None,
) -> list[LiveActor]:
    """Project live socket-connected (`present` / `listen`) listeners into LiveActors."""
    if hearing is None:
        return []
    now = clock()
    live = [x for x in hearing.listeners.values() if hearing.present(x)]
    named_bases = {x.client.split("#", 1)[0] for x in live if "#" in x.client}
    wakes = active_wakes or set()

    actors: list[LiveActor] = []
    for listener in live:
        # Never show the bare connection as a duplicate when a named agent shares it.
        if "#" not in listener.client and listener.client in named_bases and not listener.listens:
            continue
        seat = hearing._seat_shown(listener)  # read-only lookup, never creates a seat
        provider, harness_id = _provider_from_listener(
            listener,
            seat=seat,
            t3_thread_provider_resolver=t3_thread_provider_resolver,
        )
        session_id = _session_id_from_where(listener.where)
        explicit_label = listener.name or (seat or {}).get("name")
        display_name = explicit_label or listener.kind or listener.client
        # Hide unnamed internal `xdive.cli mcp` transport bridge sockets (`mcp_<hex>`).
        if is_anonymous_mcp_transport(
            display_name,
            provider=provider,
            working_on=getattr(listener, "working_on", None),
            label=explicit_label,
        ):
            continue
        voice = hearing.voices.get(display_name) or (seat or {}).get("voice") or None

        held = hearing.held(listener)
        wake_busy = bool(is_busy(listener.client)) if is_busy is not None else False
        busy = listener.waiting > 0 or listener.client in wakes or wake_busy
        status = "working" if (busy or held) else "idle"
        ephemeral = bool(getattr(listener, "ephemeral", False))
        if not ephemeral and listener.kind and "subagent" in listener.kind.lower():
            ephemeral = True
        working_on = getattr(listener, "working_on", None) or (
            "Listening live" if listener.waiting > 0 else ("Connected live" if held else None)
        )
        aliases = []
        if listener.chosen and listener.chosen != display_name:
            aliases.append(listener.chosen)
        if listener.client != display_name:
            aliases.append(listener.client)

        actors.append(
            LiveActor(
                id=f"present:{listener.client}",
                name=display_name,
                provider=provider,
                ephemeral=ephemeral,
                status=status,
                transport="socket",
                working_on=working_on,
                voice=voice,
                speaking=False,
                on_call=True,
                source="socket",
                session_id=session_id,
                client_id=listener.client,
                where=dict(listener.where),
                harness_id=harness_id,
                aliases=aliases,
                seen_at=now,
            )
        )
    return actors


# ------------------------------------------------------------------ Unified Registry & Two-Way Steering


HarnessBridgeHook = Callable[[LiveActor, dict[str, Any]], Any]


def _default_antigravity_roots() -> list[Path]:
    env = os.environ.get("ACTOR_ANTIGRAVITY_ROOTS")
    if env:
        return [Path(p).expanduser() for p in env.split(os.pathsep) if p.strip()]
    return [Path.home() / ".t3" / "userdata" / "providers" / "antigravity"]


def _default_t3_roots() -> list[Path]:
    env = os.environ.get("ACTOR_T3_THREADS_ROOTS")
    if env:
        return [Path(p).expanduser() for p in env.split(os.pathsep) if p.strip()]
    return [Path.home() / ".t3" / "userdata" / "threads"]


class LiveActorRegistry:
    """Unified live actor space combining discovery, deduplication, ephemeral lifecycle, and two-way steering."""

    def __init__(
        self,
        *,
        hearing: Any = None,
        active_wakes: set[str] | None = None,
        antigravity_roots: list[Path] | None = None,
        t3_roots: list[Path] | None = None,
        t3_state_dbs: list[Path] | None = None,
        process_scanner: Callable[[], list[ProcessInfo]] | None = None,
        cwd_reader: Callable[[int], str | None] | None = None,
        harness_catalog: list[dict[str, Any]] | None = None,
        harness_loader: Callable[[], dict[str, Any] | list[dict[str, Any]]] | None = None,
        is_busy: Callable[[str], bool] | None = None,
        extra_ignored_executables: Iterable[str] | None = None,
        inbox_dir: Path | None = None,
        signing_key: bytes | None = None,
        signing_key_path: Path | None = None,
        clock: Callable[[], float] = time.monotonic,
        wall_clock: Callable[[], float] = time.time,
        now_dt: Callable[[], datetime] | None = None,
        active_window_s: float = DEFAULT_ACTIVE_WINDOW_S,
        working_window_s: float = DEFAULT_WORKING_WINDOW_S,
        process_working_window_s: float | None = None,
        pinned_actor_ids: Iterable[str] | None = None,
        dissolve_grace_s: float = DEFAULT_DISSOLVE_GRACE_S,
        probe_v80_7: bool = True,
    ) -> None:
        self.hearing = hearing
        self.active_wakes = active_wakes if active_wakes is not None else set()
        self.antigravity_roots = (
            list(antigravity_roots) if antigravity_roots is not None else _default_antigravity_roots()
        )
        self.t3_roots = list(t3_roots) if t3_roots is not None else _default_t3_roots()
        self.t3_state_dbs = list(t3_state_dbs) if t3_state_dbs is not None else _default_t3_state_dbs()
        self.process_scanner = process_scanner if process_scanner is not None else default_process_scanner
        self.cwd_reader = cwd_reader
        self._harness_catalog = harness_catalog
        self._harness_loader = harness_loader
        self._is_busy = is_busy
        self._extra_ignored_executables = tuple(extra_ignored_executables) if extra_ignored_executables else ()
        self._probe_v80_7 = probe_v80_7
        self.inbox_dir = Path(inbox_dir) if inbox_dir is not None else DEFAULT_INBOX_DIR
        self._signing_key = signing_key
        self._signing_key_path = signing_key_path or DEFAULT_SIGNING_KEY_PATH
        self.clock = clock
        self.wall_clock = wall_clock
        self.now_dt = now_dt
        self.active_window_s = active_window_s
        self.working_window_s = working_window_s
        self.process_working_window_s = process_working_window_s
        self.pinned_actor_ids: set[str] = {
            str(x).strip() for x in (pinned_actor_ids or ()) if str(x).strip()
        }
        self.dissolve_grace_s = dissolve_grace_s
        self._tracked: dict[str, LiveActor] = {}
        self._bridge_hooks: dict[str, HarnessBridgeHook] = {}
        self.targeted_actor_ids: list[str] = []

    def pin_actor(self, actor_id: str) -> None:
        clean = str(actor_id or "").strip()
        if clean:
            self.pinned_actor_ids.add(clean)
            existing = self.resolve_actor(clean)
            if existing is not None:
                existing.pinned = True
                existing.active_strip = True
                existing.is_idle_zombie = False

    def unpin_actor(self, actor_id: str) -> None:
        clean = str(actor_id or "").strip()
        if clean:
            self.pinned_actor_ids.discard(clean)
            existing = self.resolve_actor(clean)
            if existing is not None:
                existing.pinned = False
                eff_window = self._effective_process_working_window_s()
                recent_ok = (
                    existing.recent_activity_age_s is not None
                    and existing.recent_activity_age_s <= eff_window
                )
                if existing.source == "process":
                    existing.active_strip = bool(existing.on_call or recent_ok or existing.pinned)
                    existing.is_idle_zombie = not existing.active_strip

    def _effective_process_working_window_s(self) -> float:
        if self.process_working_window_s is not None:
            return float(self.process_working_window_s)
        cfg = load_activity_truth_config()
        return float(cfg.get("working_window_s", DEFAULT_PROCESS_WORKING_WINDOW_S))

    @property
    def harness_catalog(self) -> list[dict[str, Any]]:
        if self._harness_catalog is None:
            self._harness_catalog = load_harness_catalog(
                probe_v80_7=self._probe_v80_7,
                harness_loader=self._harness_loader,
            )
        return self._harness_catalog

    @property
    def signing_key(self) -> bytes:
        if self._signing_key is None:
            self._signing_key = _load_or_create_signing_key(self._signing_key_path)
        return self._signing_key

    def register_bridge_hook(self, harness_or_provider: str, hook: HarnessBridgeHook) -> None:
        """Register a steering bridge callback for a harness id, provider key, or '*'."""
        self._bridge_hooks[harness_or_provider.strip().lower()] = hook

    def _bridge_for(self, actor: LiveActor) -> tuple[str | None, HarnessBridgeHook | None]:
        for key in (actor.harness_id, actor.provider, "*"):
            if key and key.lower() in self._bridge_hooks:
                return key.lower(), self._bridge_hooks[key.lower()]
        return None, None

    # ------------------------------------------------------------------ Deduplication & Lifecycle

    @staticmethod
    def _matches_existing(existing: LiveActor, candidate: LiveActor) -> bool:
        if existing.id == candidate.id:
            return True
        if existing.session_id and candidate.session_id and existing.session_id == candidate.session_id:
            return True
        if existing.pid is not None and candidate.pid is not None and existing.pid == candidate.pid:
            return True
        # Never collapse an ephemeral spawned subagent into a persistent parent session (or vice versa).
        if existing.ephemeral != candidate.ephemeral:
            return False
        # Merge a persistent socket-connected Antigravity parent (e.g. `present:t3-neon-5bab9ceb#neon`
        # whose `where` only carries `T3CODE_THREAD_ID`) with its live disk Antigravity parent conversation
        # (`agy:<uuid>`), while leaving every distinct child subagent (`ephemeral=True`) separate.
        if (
            existing.source == "socket"
            and candidate.source == "antigravity"
            and not existing.ephemeral
            and not candidate.ephemeral
            and existing.provider == "antigravity"
            and candidate.provider == "antigravity"
            and not existing.where.get("AGY_CONVERSATION_ID")
            and not candidate.explicit_name
        ):
            return True
        # Deduplicate same-name socket actor and discovered session/process of compatible provider.
        if existing.name.casefold() == candidate.name.casefold():
            if (
                existing.provider == candidate.provider
                or existing.provider == "custom"
                or candidate.provider == "custom"
            ):
                return True
        return False

    @staticmethod
    def _merge_actor(primary: LiveActor, secondary: LiveActor) -> LiveActor:
        """Keep primary's higher-fidelity transport/identity while enriching missing metadata."""
        merged = dataclasses.replace(primary)
        merged.on_call = bool(primary.on_call or secondary.on_call)
        merged.pinned = bool(primary.pinned or secondary.pinned)
        if primary.recent_activity_age_s is not None and secondary.recent_activity_age_s is not None:
            merged.recent_activity_age_s = min(primary.recent_activity_age_s, secondary.recent_activity_age_s)
        elif merged.recent_activity_age_s is None:
            merged.recent_activity_age_s = secondary.recent_activity_age_s
        if merged.on_call or merged.pinned or primary.active_strip or secondary.active_strip:
            merged.active_strip = True
            merged.is_idle_zombie = False
        if not _is_specific_model_provider(merged.provider) and _is_specific_model_provider(secondary.provider):
            merged.provider = secondary.provider
        elif merged.provider == "custom" and secondary.provider != "custom":
            merged.provider = secondary.provider
        if not merged.working_on and secondary.working_on:
            merged.working_on = secondary.working_on
        elif merged.working_on in ("Connected live", "Listening live") and secondary.working_on:
            merged.working_on = secondary.working_on
        if not merged.session_id and secondary.session_id:
            merged.session_id = secondary.session_id
        if merged.pid is None and secondary.pid is not None:
            merged.pid = secondary.pid
        if not merged.cwd and secondary.cwd:
            merged.cwd = secondary.cwd
        if not merged.harness_id and secondary.harness_id:
            merged.harness_id = secondary.harness_id
        if secondary.where:
            merged.where = {**secondary.where, **merged.where}
        for alias in (secondary.id, secondary.name, *secondary.aliases):
            if alias and alias != merged.name and alias not in merged.aliases:
                merged.aliases.append(alias)
        return merged

    def _assign_spoken_names(self, unified: list[LiveActor]) -> None:
        """Assign real spoken call-names & voices from `give-each-ai-a-name-and-voice` to unnamed
        Antigravity conversations and spawned subagents (never leaving raw `Antigravity · <8hex>`)."""
        seats = getattr(self.hearing, "seats", None) if self.hearing is not None else None
        seats_mod = _load_sibling_seats_module()
        if seats is None and seats_mod is None:
            return

        taken_folded: set[str] = set()
        live_seat_keys: list[str] = []
        if seats is not None:
            for row in seats.seats.values():
                if isinstance(row, dict) and row.get("name"):
                    taken_folded.add(str(row["name"]).casefold())
        for actor in unified:
            if actor.explicit_name or actor.source != "antigravity":
                base_name = actor.name.split(" · ", 1)[0].strip()
                if base_name:
                    taken_folded.add(base_name.casefold())
            if actor.session_id:
                live_seat_keys.append(f"session:{actor.session_id}")

        for actor in unified:
            if actor.source != "antigravity" or not actor.session_id:
                continue
            seat_key = f"session:{actor.session_id}"
            # Preserve explicit names (`meta.role`, `meta.name`, `Role:`), only enriching voice if a seat exists.
            if actor.explicit_name:
                if seats is not None and not actor.voice:
                    saved = seats.resolve(seat_key)
                    if saved and saved.get("voice"):
                        actor.voice = str(saved["voice"])
                continue

            call_name: str | None = None
            voice: str | None = actor.voice

            if seats is not None:
                saved = seats.resolve(seat_key)
                if saved is not None:
                    call_name = str(saved.get("name") or "").strip() or None
                    voice = str(saved.get("voice") or "").strip() or voice
                elif not actor.ephemeral:
                    assigned = seats.assign(seat_key, live=live_seat_keys, provider=actor.provider)
                    call_name = str(assigned.get("name") or "").strip() or None
                    voice = str(assigned.get("voice") or "").strip() or voice
                else:
                    # Ephemeral subagent: synthesize a collision-free person-style spoken call-name
                    # via canonical `give-each-ai-a-name-and-voice` without bloating persistent `seats.json`.
                    if seats_mod is not None:
                        call_name = seats_mod.generate_call_name(seat_key, taken_folded)
                    if not voice and hasattr(seats, "_pick_voice"):
                        picked = seats._pick_voice(live_seat_keys, key=seat_key)
                        if picked:
                            voice = picked
            elif seats_mod is not None:
                call_name = seats_mod.generate_call_name(seat_key, taken_folded)

            if call_name:
                taken_folded.add(call_name.casefold())
                short_role = _compact_role(actor.subagent_role) if actor.subagent_role else ""
                if short_role and short_role.casefold() != call_name.casefold():
                    actor.name = f"{call_name} · {short_role}"
                else:
                    actor.name = call_name
                for alias in (call_name, short_role, actor.subagent_role or ""):
                    if alias and alias != actor.name and alias not in actor.aliases:
                        actor.aliases.append(alias)
            elif actor.subagent_role:
                actor.name = _compact_role(actor.subagent_role) or actor.subagent_role[:36]

            if voice:
                actor.voice = voice

    def _collect_fresh(self) -> list[LiveActor]:
        """Collect actors from all real sources in priority order and deduplicate cleanly."""
        t3_provider_resolver = lambda tid: resolve_t3_thread_provider(tid, state_db_paths=self.t3_state_dbs)
        socket_actors = discover_socket_actors(
            hearing=self.hearing,
            active_wakes=self.active_wakes,
            is_busy=self._is_busy,
            clock=self.clock,
            t3_thread_provider_resolver=t3_provider_resolver,
        )
        agy_actors = discover_antigravity_actors(
            roots=self.antigravity_roots,
            wall_clock=self.wall_clock,
            clock=self.clock,
            active_window_s=self.active_window_s,
            working_window_s=self.working_window_s,
        )
        t3_actors = discover_t3_threads(
            roots=self.t3_roots,
            wall_clock=self.wall_clock,
            clock=self.clock,
            active_window_s=self.active_window_s,
            t3_thread_provider_resolver=t3_provider_resolver,
        )
        proc_actors = discover_process_actors(
            harness_catalog=self.harness_catalog,
            scanner=self.process_scanner,
            cwd_reader=self.cwd_reader,
            clock=self.clock,
            extra_ignored_executables=self._extra_ignored_executables,
            working_window_s=self._effective_process_working_window_s(),
            pinned_actor_ids=self.pinned_actor_ids,
        )

        unified: list[LiveActor] = []
        for actor in (*socket_actors, *agy_actors, *t3_actors, *proc_actors):
            # Mark harness transport when a non-socket actor has a registered bridge hook.
            if actor.transport != "socket" and self._bridge_for(actor)[1] is not None:
                actor.transport = "harness"
            merged_idx = None
            for idx, existing in enumerate(unified):
                if self._matches_existing(existing, actor):
                    merged_idx = idx
                    break
            if merged_idx is not None:
                unified[merged_idx] = self._merge_actor(unified[merged_idx], actor)
            else:
                unified.append(actor)
        self._assign_spoken_names(unified)
        return unified

    def refresh(self) -> list[LiveActor]:
        """Run one non-blocking discovery + ephemeral lifecycle pass and return unified live actors."""
        now = self.clock()
        fresh = self._collect_fresh()
        fresh_by_id = {a.id: a for a in fresh}

        next_tracked: dict[str, LiveActor] = {}

        # 1. Process currently observed actors
        for aid, actor in fresh_by_id.items():
            prev = self._tracked.get(aid)
            actor.dissolve_after_s = self.dissolve_grace_s
            if actor.ephemeral and actor.status == "idle":
                # Finished ephemeral subagent: smoothly dissolve if we saw it live, else skip cold history.
                if prev is not None:
                    if prev.dissolving_since is None:
                        actor.status = "dissolving"
                        actor.dissolving_since = now
                        next_tracked[aid] = actor
                    elif now - prev.dissolving_since < self.dissolve_grace_s:
                        actor.status = "dissolving"
                        actor.dissolving_since = prev.dissolving_since
                        next_tracked[aid] = actor
                    # Else grace elapsed -> cleanly removed!
                continue
            actor.dissolving_since = None
            next_tracked[aid] = actor

        # 2. Handle previously tracked actors no longer in the fresh scan
        for aid, prev in self._tracked.items():
            if aid in fresh_by_id:
                continue
            if prev.ephemeral:
                if prev.dissolving_since is None:
                    dissolving = dataclasses.replace(
                        prev,
                        status="dissolving",
                        dissolving_since=now,
                        dissolve_after_s=self.dissolve_grace_s,
                    )
                    next_tracked[aid] = dissolving
                elif now - prev.dissolving_since < self.dissolve_grace_s:
                    next_tracked[aid] = prev
                # Else grace elapsed -> cleanly removed!
            else:
                # Persistent actor: socket actors disappear when closed; persistent sessions stay parked only
                # while still backed by their source (fresh_by_id). A disappeared socket/process is dropped.
                continue

        self._tracked = next_tracked
        return self.actors()

    def actors(
        self,
        *,
        provider: str | None = None,
        ephemeral: bool | None = None,
        include_dissolving: bool = True,
        active_strip_only: bool = False,
    ) -> list[LiveActor]:
        """Return currently tracked live actors sorted stably: speaking -> working -> idle -> dissolving."""
        rank = {"working": 1, "idle": 2, "dissolving": 3}
        out = list(self._tracked.values())
        if provider:
            wanted_prov = normalize_provider(provider)
            out = [a for a in out if a.provider == wanted_prov]
        if ephemeral is not None:
            out = [a for a in out if a.ephemeral is ephemeral]
        if not include_dissolving:
            out = [a for a in out if a.status != "dissolving"]
        if active_strip_only:
            out = [a for a in out if a.active_strip and not a.is_idle_zombie]
        out.sort(
            key=lambda a: (
                0 if a.speaking else (1 if a.on_call else 2),
                rank.get(a.status, 4),
                a.ephemeral,
                a.name.casefold(),
                a.id,
            )
        )
        return out

    def active_strip_actors(
        self,
        *,
        provider: str | None = None,
        ephemeral: bool | None = None,
        include_dissolving: bool = True,
    ) -> list[LiveActor]:
        """Return live actors eligible for the active strip (excluding idle zombie OS terminal processes)."""
        return self.actors(
            provider=provider,
            ephemeral=ephemeral,
            include_dissolving=include_dissolving,
            active_strip_only=True,
        )

    def to_live_dicts(
        self,
        *,
        provider: str | None = None,
        ephemeral: bool | None = None,
        include_dissolving: bool = True,
        active_strip_only: bool = False,
    ) -> list[dict[str, Any]]:
        now = self.clock()
        return [
            a.to_live_dict(now=now)
            for a in self.actors(
                provider=provider,
                ephemeral=ephemeral,
                include_dissolving=include_dissolving,
                active_strip_only=active_strip_only,
            )
        ]

    def to_active_strip_dicts(
        self,
        *,
        provider: str | None = None,
        ephemeral: bool | None = None,
        include_dissolving: bool = True,
    ) -> list[dict[str, Any]]:
        return self.to_live_dicts(
            provider=provider,
            ephemeral=ephemeral,
            include_dissolving=include_dissolving,
            active_strip_only=True,
        )

    def to_actor_seen_rows(self) -> list[dict[str, Any]]:
        """Unified live actors shaped for `actors.updated` UI roster events."""
        return [a.to_actor_seen() for a in self.actors(include_dissolving=True)]

    def to_fan_rows(self) -> list[dict[str, Any]]:
        return [a.to_fan_row() for a in self.actors(include_dissolving=False)]

    # ------------------------------------------------------------------ Target Resolution & Steering

    def resolve_actor(self, actor_id_or_name: str) -> LiveActor | None:
        """Resolve an actor by canonical id, client_id, session_id, name, or alias."""
        wanted = (actor_id_or_name or "").strip()
        if not wanted:
            return None
        if wanted in self._tracked:
            return self._tracked[wanted]
        low = wanted.casefold()
        for actor in self._tracked.values():
            if actor.client_id and actor.client_id.casefold() == low:
                return actor
            if actor.session_id and actor.session_id.casefold() == low:
                return actor
            if actor.name.casefold() == low:
                return actor
            if any(al.casefold() == low for al in actor.aliases):
                return actor
        return None

    def find_addressed_actor(self, text: str) -> LiveActor | None:
        """Find the first live actor explicitly named in spoken/typed `text`."""
        if not text:
            return None

        matches: list[tuple[int, int, LiveActor]] = []
        for actor in self._tracked.values():
            if actor.status == "dissolving":
                continue
            for candidate in (actor.name, *actor.aliases):
                if not candidate or len(candidate.strip()) < 2:
                    continue
                hit = name_pattern(candidate).search(text)
                if hit:
                    matches.append((hit.start(), -len(candidate), actor))
                    break
        if not matches:
            return None
        return min(matches, key=lambda item: item[:2])[2]

    def _write_inbox_envelope(self, actor: LiveActor, envelope: dict[str, Any]) -> Path:
        self.inbox_dir.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(self.inbox_dir, 0o700)
        except OSError:
            pass
        inbox_path = self.inbox_dir / f"{safe_actor_filename(actor.id)}.jsonl"
        line = json.dumps(envelope, ensure_ascii=False, sort_keys=True) + "\n"
        fd = os.open(str(inbox_path), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        try:
            fh = os.fdopen(fd, "a", encoding="utf-8")
        except Exception:
            os.close(fd)
            raise
        with fh:
            fh.write(line)
        return inbox_path

    def route_to_actor(
        self,
        actor: LiveActor,
        text: str,
        *,
        modality: str = "text",
        from_actor: str = "person",
        gesture: dict[str, Any] | None = None,
        invoke_bridge: bool = True,
    ) -> dict[str, Any]:
        """Route a voice/text/gesture steering message to `actor` via its native transport adapter."""
        mod = str(modality or "text").strip().lower()
        if mod not in VALID_MODALITIES:
            raise ValueError(f"invalid modality {modality!r}; expected one of {sorted(VALID_MODALITIES)}")

        clean_text = str(text or "").strip()
        if not clean_text:
            if mod == "gesture" and isinstance(gesture, dict) and gesture:
                gkind = str(gesture.get("kind") or "gesture").strip()
                clean_text = f"[{gkind}]"
            else:
                raise ValueError("actor_steer requires non-empty text")

        sent_at = _iso_now(self.now_dt)
        envelope_id = f"steer_{uuid.uuid4().hex[:16]}"
        envelope: dict[str, Any] = {
            "schema_version": 1,
            "envelope_id": envelope_id,
            "actor_id": actor.id,
            "actor_name": actor.name,
            "provider": actor.provider,
            "harness_id": actor.harness_id,
            "modality": mod,
            "from_actor": from_actor,
            "text": clean_text,
            "gesture": gesture if isinstance(gesture, dict) else None,
            "sent_at": sent_at,
        }
        envelope["signature"] = sign_steering_envelope(envelope, self.signing_key)

        delivered_via: list[str] = []
        inbox_path: Path | None = None
        bridge_invoked = False
        bridge_harness: str | None = None
        bridge_result: Any = None
        socket_queued = False

        # 1. Socket-connected `present` actor -> deliver directly over live Hearing socket/queue
        listener = (
            self.hearing.listeners.get(actor.client_id) if (self.hearing is not None and actor.client_id) else None
        )
        if listener is not None and self.hearing is not None and self.hearing.present(listener):
            heard_event: dict[str, Any] = {
                "text": clean_text,
                "heard_at": sent_at,
                "addressed": actor.name,
                "to": actor.name,
                "modality": mod,
                "from_actor": from_actor,
                "actor_id": actor.id,
                "envelope_id": envelope_id,
            }
            if isinstance(gesture, dict):
                heard_event["gesture"] = gesture
            self.hearing.talking_to = (listener.client, self.hearing.clock())
            woke = (
                not listener.waiting
                and self.hearing.on_unanswered is not None
                and self.hearing.on_unanswered(listener, heard_event)
            )
            if not woke:
                listener.heard.append(heard_event)
                listener.wake.set()
                socket_queued = True
            delivered_via.append("socket")
            transport_used = "socket"
        else:
            # 2. File/inbox-backed & CLI/T3/AGY actors -> signed inbox JSONL + optional harness bridge
            inbox_path = self._write_inbox_envelope(actor, envelope)
            delivered_via.append("inbox")
            transport_used = "inbox"

            if invoke_bridge:
                hook_key, hook = self._bridge_for(actor)
                if hook is not None:
                    bridge_result = hook(actor, envelope)
                    bridge_invoked = True
                    bridge_harness = actor.harness_id or hook_key
                    delivered_via.append("harness")
                    transport_used = "harness"

        return {
            "ok": True,
            "envelope_id": envelope_id,
            "actor_id": actor.id,
            "actor_name": actor.name,
            "provider": actor.provider,
            "ephemeral": actor.ephemeral,
            "modality": mod,
            "from_actor": from_actor,
            "transport": transport_used,
            "delivered_via": delivered_via,
            "socket_queued": socket_queued,
            "inbox_path": str(inbox_path) if inbox_path is not None else None,
            "signature": envelope["signature"],
            "bridge_invoked": bridge_invoked,
            "bridge_harness": bridge_harness,
            "bridge_result": bridge_result,
            "sent_at": sent_at,
        }

    def steer_actor(
        self,
        actor_id: str,
        text: str,
        *,
        modality: str = "text",
        from_actor: str = "person",
        gesture: dict[str, Any] | None = None,
        invoke_bridge: bool = True,
        refresh_if_missing: bool = True,
    ) -> dict[str, Any]:
        """Resolve `actor_id` (or name/alias) in the unified space and steer it."""
        actor = self.resolve_actor(actor_id)
        if actor is None and refresh_if_missing:
            self.refresh()
            actor = self.resolve_actor(actor_id)
        if actor is None:
            raise ValueError(f"unknown live actor: {actor_id!r}")
        return self.route_to_actor(
            actor,
            text,
            modality=modality,
            from_actor=from_actor,
            gesture=gesture,
            invoke_bridge=invoke_bridge,
        )

    def set_targeted_actor_ids(self, actor_ids: Iterable[str] | None) -> list[str]:
        """Set explicit multi-target subset (`[]` = ALL live actors)."""
        if not actor_ids:
            self.targeted_actor_ids = []
            return []
        cleaned: list[str] = []
        seen: set[str] = set()
        for raw in actor_ids:
            if not isinstance(raw, str):
                continue
            aid = raw.strip()
            if aid and aid not in seen:
                seen.add(aid)
                cleaned.append(aid)
        self.targeted_actor_ids = cleaned
        return list(self.targeted_actor_ids)

    def targeted_actors(self, actor_ids: Iterable[str] | None = None) -> list[LiveActor]:
        """Return currently targeted live actors (empty selection -> ALL live non-dissolving actors)."""
        ids = list(actor_ids) if actor_ids is not None else list(self.targeted_actor_ids)
        if not ids:
            return self.actors(include_dissolving=False)
        out: list[LiveActor] = []
        seen: set[str] = set()
        for aid in ids:
            actor = self.resolve_actor(aid)
            if actor is not None and actor.status != "dissolving" and actor.id not in seen:
                seen.add(actor.id)
                out.append(actor)
        return out

    def steer_actors(
        self,
        actor_ids: Iterable[str],
        text: str,
        *,
        modality: str = "text",
        from_actor: str = "person",
        gesture: dict[str, Any] | None = None,
        invoke_bridge: bool = True,
        refresh_if_missing: bool = True,
    ) -> list[dict[str, Any]]:
        """Steer N live actors in one batch (empty `actor_ids` steers all currently targeted/live actors)."""
        raw_ids = [str(x).strip() for x in actor_ids if isinstance(x, str) and str(x).strip()]
        targets = self.targeted_actors(raw_ids if raw_ids else None)
        if not targets and refresh_if_missing:
            self.refresh()
            targets = self.targeted_actors(raw_ids if raw_ids else None)
        if not targets:
            raise ValueError(f"no live actors matched targets: {raw_ids!r}")
        return [
            self.route_to_actor(
                actor,
                text,
                modality=modality,
                from_actor=from_actor,
                gesture=gesture,
                invoke_bridge=invoke_bridge,
            )
            for actor in targets
        ]
