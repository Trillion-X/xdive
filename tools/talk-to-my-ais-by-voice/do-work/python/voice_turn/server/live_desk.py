"""Live Desk: bounded multimodal hot ring buffer + local-first stay_quiet nuance gate.

Work Package 1 (Pattern 30 + Pattern 63):
  O(hot working set) bounded append-only ring buffer holding recent events across ANY open
  modality string (`voice`, `typed`, `screen_delta`, `mouse_mark`, `file_drop`, or custom
  DATA modalities — zero closed enums). Zero cloud or database writes on ambient observations.

Work Package 2 (Pattern 81 + Pattern 110 + Pattern 67):
  DATA-driven (`read-data/live-desk.json`) local-first nuance gate with an open effect
  registry (`stay_quiet`, `act_now`, `steer_worker`, `cancel_worker`, `hand_out_worker`,
  `coalesce_pending`, extensible at runtime via `register_effect(name, fn)`), monotonic
  conversation window (`time.monotonic_ns()` — immune to wall-clock rollback), and compact
  hot-context attachment on explicit triggers.
"""

from __future__ import annotations

import json
import os
import re
import time
from collections import deque
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterable, Sequence

from . import turn_router

_TOOL_ROOT = Path(__file__).resolve().parents[4]
_DEFAULT_DATA_PATH = _TOOL_ROOT / "read-data" / "live-desk.json"

_CFG_CACHE: tuple[str, float, dict[str, Any]] | None = None

DEFAULT_MAX_EVENTS = 256
DEFAULT_WINDOW_MS = 300_000  # 5 minutes
DEFAULT_MAX_TEXT_CHARS = 2000
DEFAULT_MAX_BYTES = 524_288  # 512 KiB hot RAM ceiling
DEFAULT_ATTACH_MAX_ITEMS = 12
DEFAULT_ATTACH_MAX_CHARS = 2400
DEFAULT_CONVERSATION_WINDOW_MS = 45_000


def default_clock_ms() -> int:
    """Strictly monotonic millisecond clock (Pattern 67 — immune to wall-clock jumps)."""
    return time.monotonic_ns() // 1_000_000


def _parse_bool_env(name: str) -> bool | None:
    raw = os.environ.get(name)
    if raw is None or not raw.strip():
        return None
    lowered = raw.strip().lower()
    if lowered in ("1", "true", "yes", "on"):
        return True
    if lowered in ("0", "false", "no", "off"):
        return False
    return None


def _parse_int_env(name: str) -> int | None:
    raw = os.environ.get(name)
    if raw is None or not raw.strip():
        return None
    try:
        val = int(raw.strip())
    except ValueError:
        return None
    return val if val >= 0 else None


def load_live_desk_config(path: Path | str | None = None) -> dict[str, Any]:
    """Read `read-data/live-desk.json` (or `XDIVE_LIVE_DESK_CONFIG` override), cached by mtime."""
    global _CFG_CACHE
    env_path = os.environ.get("XDIVE_LIVE_DESK_CONFIG")
    target = Path(path) if path is not None else (Path(env_path).expanduser() if env_path else _DEFAULT_DATA_PATH)
    key = str(target)
    try:
        mtime = target.stat().st_mtime
    except OSError:
        return {}
    if _CFG_CACHE is not None and _CFG_CACHE[0] == key and _CFG_CACHE[1] == mtime:
        return _CFG_CACHE[2]
    try:
        parsed = json.loads(target.read_text(encoding="utf-8"))
        data = parsed if isinstance(parsed, dict) else {}
    except (OSError, ValueError):
        data = {}
    _CFG_CACHE = (key, mtime, data)
    return data


def _name_pattern(name: str) -> re.Pattern[str]:
    words = re.findall(r"[^\W_]+", name)
    if not words:
        return re.compile(r"(?!x)x")
    return re.compile(r"(?<![^\W_])" + r"[\s\-_]*".join(map(re.escape, words)) + r"(?![^\W_])", re.IGNORECASE)


def _match_actor_name(text: str, known_actors: Sequence[str]) -> str | None:
    if not text or not known_actors:
        return None
    hits: list[tuple[int, int, str]] = []
    for raw in known_actors:
        name = str(raw or "").strip()
        if not name:
            continue
        m = _name_pattern(name).search(text)
        if m is not None:
            hits.append((m.start(), -len(name), name))
    if not hits:
        return None
    return min(hits, key=lambda item: item[:2])[2]


@dataclass(frozen=True)
class LiveDeskEvent:
    """Single immutable hot-ring observation across any open modality."""

    seq: int
    monotonic_ms: int
    actor: str
    modality: str
    text: str
    payload_ref: str | None = None
    context_refs: tuple[str, ...] = ()

    def approx_bytes(self) -> int:
        base = 64 + len(self.actor) + len(self.modality) + len(self.text)
        if self.payload_ref:
            base += len(self.payload_ref)
        for ref in self.context_refs:
            base += len(ref)
        return base

    def to_dict(self) -> dict[str, Any]:
        return {
            "seq": self.seq,
            "monotonic_ms": self.monotonic_ms,
            "actor": self.actor,
            "modality": self.modality,
            "text": self.text,
            "payload_ref": self.payload_ref,
            "context_refs": list(self.context_refs),
        }


class HotRingBuffer:
    """Bounded O(hot working set) append-only multimodal ring buffer (zero disk/cloud writes)."""

    def __init__(
        self,
        *,
        max_events: int = DEFAULT_MAX_EVENTS,
        window_ms: int = DEFAULT_WINDOW_MS,
        max_text_chars: int = DEFAULT_MAX_TEXT_CHARS,
        max_bytes: int = DEFAULT_MAX_BYTES,
        clock_ms: Callable[[], int] = default_clock_ms,
    ) -> None:
        self.max_events = max(1, int(max_events))
        self.window_ms = max(0, int(window_ms))
        self.max_text_chars = max(32, int(max_text_chars))
        self.max_bytes = max(1024, int(max_bytes))
        self.clock_ms = clock_ms
        self._events: deque[LiveDeskEvent] = deque()
        self._seq: int = 0
        self._last_ms: int | None = None
        self._total_bytes: int = 0

    def _now_ms(self) -> int:
        raw = int(self.clock_ms())
        if self._last_ms is not None and raw < self._last_ms:
            return self._last_ms
        self._last_ms = raw
        return raw

    def append(
        self,
        actor: str,
        modality: str,
        text: str,
        *,
        payload_ref: str | None = None,
        context_refs: Sequence[str] = (),
        monotonic_ms: int | None = None,
    ) -> LiveDeskEvent:
        """Append one event across ANY open modality string; evicts oldest when over capacity."""
        clean_actor = str(actor or "person").strip() or "person"
        clean_modality = str(modality or "unknown").strip() or "unknown"
        clean_text = str(text or "").strip()
        if len(clean_text) > self.max_text_chars:
            clean_text = clean_text[: self.max_text_chars - 1].rstrip() + "…"
        clean_ref = str(payload_ref).strip() if payload_ref else None
        clean_ctx = tuple(str(r).strip() for r in (context_refs or ()) if str(r or "").strip())

        now = self._now_ms() if monotonic_ms is None else max(int(monotonic_ms), self._last_ms or 0)
        self._last_ms = now
        self._seq += 1

        event = LiveDeskEvent(
            seq=self._seq,
            monotonic_ms=now,
            actor=clean_actor,
            modality=clean_modality,
            text=clean_text,
            payload_ref=clean_ref,
            context_refs=clean_ctx,
        )
        self._events.append(event)
        self._total_bytes += event.approx_bytes()

        while len(self._events) > self.max_events:
            evicted = self._events.popleft()
            self._total_bytes = max(0, self._total_bytes - evicted.approx_bytes())
        while self._total_bytes > self.max_bytes and len(self._events) > 1:
            evicted = self._events.popleft()
            self._total_bytes = max(0, self._total_bytes - evicted.approx_bytes())
        return event

    def recent_events(
        self,
        window_ms: int | None = None,
        *,
        modalities: Iterable[str] | None = None,
        limit: int | None = None,
        exclude_seq: int | None = None,
    ) -> list[LiveDeskEvent]:
        """Return events within `window_ms` (oldest -> newest), optionally filtered by open modalities."""
        now = self._now_ms()
        eff_window = self.window_ms if window_ms is None else max(0, int(window_ms))
        mod_set = {str(m).strip() for m in modalities if str(m).strip()} if modalities is not None else None

        matched: list[LiveDeskEvent] = []
        for ev in self._events:
            if exclude_seq is not None and ev.seq == exclude_seq:
                continue
            age = max(0, now - ev.monotonic_ms)
            if age > eff_window:
                continue
            if mod_set is not None and ev.modality not in mod_set:
                continue
            matched.append(ev)

        if limit is not None and limit >= 0 and len(matched) > limit:
            matched = matched[-limit:]
        return matched

    def recent_context(
        self,
        window_ms: int | None = None,
        *,
        modalities: Iterable[str] | None = None,
        max_items: int = DEFAULT_ATTACH_MAX_ITEMS,
        max_chars: int = DEFAULT_ATTACH_MAX_CHARS,
        exclude_seq: int | None = None,
    ) -> dict[str, Any]:
        """Return a compact structured snapshot + human/agent-readable summary of the rolling window."""
        now = self._now_ms()
        eff_window = self.window_ms if window_ms is None else max(0, int(window_ms))
        events = self.recent_events(
            window_ms=eff_window,
            modalities=modalities,
            limit=max_items,
            exclude_seq=exclude_seq,
        )

        lines: list[str] = []
        for ev in events:
            age_s = max(0, now - ev.monotonic_ms) // 1000
            ref_part = f" (ref={ev.payload_ref})" if ev.payload_ref else ""
            ctx_part = f" [refs={','.join(ev.context_refs)}]" if ev.context_refs else ""
            lines.append(f"[{ev.modality} -{age_s}s] {ev.actor}: {ev.text}{ref_part}{ctx_part}")

        # Keep freshest lines within the character budget.
        while len(lines) > 1 and sum(len(ln) + 1 for ln in lines) > max_chars:
            lines.pop(0)
            events = events[1:]
        summary = "\n".join(lines)
        if len(summary) > max_chars:
            summary = summary[-max_chars:]

        return {
            "window_ms": eff_window,
            "now_monotonic_ms": now,
            "count": len(events),
            "modalities": sorted({ev.modality for ev in events}),
            "events": [ev.to_dict() for ev in events],
            "summary": summary,
        }

    def clear(self) -> None:
        self._events.clear()
        self._total_bytes = 0

    def __len__(self) -> int:
        return len(self._events)

    def stats(self) -> dict[str, Any]:
        return {
            "size": len(self._events),
            "max_events": self.max_events,
            "bytes": self._total_bytes,
            "max_bytes": self.max_bytes,
            "window_ms": self.window_ms,
            "last_seq": self._seq,
        }


@dataclass
class NuanceDecision:
    """Output of the local-first Live Desk nuance gate."""

    effect: str
    reason: str
    event: LiveDeskEvent
    addressed_actor: str | None = None
    conversation_active: bool = False
    conversation_remaining_ms: int = 0
    hot_context: dict[str, Any] | None = None
    references_prior_context: bool = False
    should_wake: bool = False
    metadata: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        return {
            "effect": self.effect,
            "reason": self.reason,
            "event": self.event.to_dict(),
            "addressed_actor": self.addressed_actor,
            "conversation_active": self.conversation_active,
            "conversation_remaining_ms": self.conversation_remaining_ms,
            "hot_context_count": int((self.hot_context or {}).get("count", 0)),
            "references_prior_context": self.references_prior_context,
            "should_wake": self.should_wake,
            "metadata": dict(self.metadata),
        }


# ---------------------------------------------------------------------------
# Open Effect Registry (Pattern 81 & Pattern 110) — zero closed enums!
# ---------------------------------------------------------------------------

EffectHandler = Callable[[NuanceDecision, dict[str, Any]], Any]

_EFFECT_HANDLERS: dict[str, EffectHandler] = {}


def register_effect(name: str, fn: EffectHandler) -> None:
    """Register (or replace) a named Live Desk effect handler globally."""
    clean = str(name or "").strip()
    if not clean:
        raise ValueError("effect name must be non-empty")
    if not callable(fn):
        raise TypeError(f"effect handler for {clean!r} must be callable")
    _EFFECT_HANDLERS[clean] = fn


def unregister_effect(name: str) -> EffectHandler | None:
    """Remove a registered global effect handler (mainly for test cleanup)."""
    return _EFFECT_HANDLERS.pop(str(name or "").strip(), None)


def get_effect_handler(name: str) -> EffectHandler | None:
    return _EFFECT_HANDLERS.get(str(name or "").strip())


def list_effects() -> tuple[str, ...]:
    return tuple(sorted(_EFFECT_HANDLERS))


def _default_stay_quiet(decision: NuanceDecision, context: dict[str, Any]) -> dict[str, Any]:
    on_quiet = context.get("on_quiet")
    if callable(on_quiet):
        on_quiet(decision)
    return {
        "effect": decision.effect,
        "dispatched": False,
        "wake_count": 0,
        "cloud_calls": 0,
        "seq": decision.event.seq,
        "reason": decision.reason,
    }


def _default_act_now(decision: NuanceDecision, context: dict[str, Any]) -> dict[str, Any]:
    dispatch_fn = context.get("dispatch")
    result = dispatch_fn(decision) if callable(dispatch_fn) else None
    return {
        "effect": decision.effect,
        "dispatched": True,
        "addressed_actor": decision.addressed_actor,
        "attached_context": decision.hot_context,
        "result": result,
    }


def _default_steer_worker(decision: NuanceDecision, context: dict[str, Any]) -> dict[str, Any]:
    steer_fn = context.get("steer")
    result = steer_fn(decision) if callable(steer_fn) else None
    return {
        "effect": decision.effect,
        "dispatched": True,
        "steered": True,
        "addressed_actor": decision.addressed_actor,
        "attached_context": decision.hot_context,
        "result": result,
    }


def _default_cancel_worker(decision: NuanceDecision, context: dict[str, Any]) -> dict[str, Any]:
    cancel_fn = context.get("cancel")
    result = cancel_fn(decision) if callable(cancel_fn) else None
    return {
        "effect": decision.effect,
        "dispatched": True,
        "cancelled": True,
        "addressed_actor": decision.addressed_actor,
        "result": result,
    }


def _default_hand_out_worker(decision: NuanceDecision, context: dict[str, Any]) -> dict[str, Any]:
    hand_out_fn = context.get("hand_out")
    result = hand_out_fn(decision) if callable(hand_out_fn) else None
    return {
        "effect": decision.effect,
        "dispatched": True,
        "handed_out": True,
        "attached_context": decision.hot_context,
        "result": result,
    }


def _default_coalesce_pending(decision: NuanceDecision, context: dict[str, Any]) -> dict[str, Any]:
    coalesce_fn = context.get("coalesce")
    result = coalesce_fn(decision) if callable(coalesce_fn) else None
    return {
        "effect": decision.effect,
        "dispatched": False,
        "coalesced": True,
        "addressed_actor": decision.addressed_actor,
        "attached_context": decision.hot_context,
        "result": result,
    }


for _name, _handler in (
    ("stay_quiet", _default_stay_quiet),
    ("act_now", _default_act_now),
    ("steer_worker", _default_steer_worker),
    ("cancel_worker", _default_cancel_worker),
    ("hand_out_worker", _default_hand_out_worker),
    ("coalesce_pending", _default_coalesce_pending),
):
    register_effect(_name, _handler)


class LiveDesk:
    """Unified hot ring buffer + local-first nuance gate + open effect dispatcher."""

    def __init__(
        self,
        *,
        cfg: Any | None = None,
        config: dict[str, Any] | None = None,
        config_path: Path | str | None = None,
        clock_ms: Callable[[], int] = default_clock_ms,
        quiet_by_default_while_unaddressed: bool | None = None,
        conversation_window_ms: int | None = None,
        max_events: int | None = None,
        window_ms: int | None = None,
    ) -> None:
        self.cfg = cfg
        self._explicit_config = config
        self._config_path = config_path
        self.clock_ms = clock_ms
        self._session_quiet_override: bool | None = quiet_by_default_while_unaddressed
        self._session_conv_window_ms: int | None = conversation_window_ms
        self._local_handlers: dict[str, EffectHandler] = {}
        self._extra_rules: list[dict[str, Any]] = []

        data = self.data_config()
        ring_cfg = data.get("ring") if isinstance(data.get("ring"), dict) else {}

        eff_max_events = (
            max_events
            if max_events is not None
            else (_parse_int_env("XDIVE_LIVE_DESK_RING_MAX_EVENTS") or int(ring_cfg.get("max_events", DEFAULT_MAX_EVENTS)))
        )
        eff_window_ms = (
            window_ms
            if window_ms is not None
            else (_parse_int_env("XDIVE_LIVE_DESK_RING_WINDOW_MS") or int(ring_cfg.get("window_ms", DEFAULT_WINDOW_MS)))
        )
        self.ring = HotRingBuffer(
            max_events=eff_max_events,
            window_ms=eff_window_ms,
            max_text_chars=int(ring_cfg.get("max_text_chars", DEFAULT_MAX_TEXT_CHARS)),
            max_bytes=int(ring_cfg.get("max_bytes", DEFAULT_MAX_BYTES)),
            clock_ms=self.clock_ms,
        )
        self._attach_max_items = int(ring_cfg.get("attach_max_items", DEFAULT_ATTACH_MAX_ITEMS))
        self._attach_max_chars = int(ring_cfg.get("attach_max_chars", DEFAULT_ATTACH_MAX_CHARS))

        # Monotonic conversation window state (Pattern 67)
        self._conv_actor: str | None = None
        self._conv_last_ms: int | None = None

        # Telemetry counters (in-memory only, zero I/O)
        self.effect_counts: dict[str, int] = {}
        self.last_decision: NuanceDecision | None = None

    def data_config(self) -> dict[str, Any]:
        if isinstance(self._explicit_config, dict):
            return self._explicit_config
        return load_live_desk_config(self._config_path)

    def configure(
        self,
        *,
        quiet_by_default_while_unaddressed: bool | None = None,
        conversation_window_ms: int | None = None,
    ) -> None:
        if quiet_by_default_while_unaddressed is not None:
            self._session_quiet_override = bool(quiet_by_default_while_unaddressed)
        if conversation_window_ms is not None:
            if conversation_window_ms < 0:
                raise ValueError("conversation_window_ms must be >= 0")
            self._session_conv_window_ms = int(conversation_window_ms)

    @property
    def quiet_by_default_while_unaddressed(self) -> bool:
        if self._session_quiet_override is not None:
            return self._session_quiet_override
        env_flag = _parse_bool_env("XDIVE_LIVE_DESK_QUIET_BY_DEFAULT")
        if env_flag is not None:
            return env_flag
        cfg_val = getattr(self.cfg, "live_desk_quiet_by_default", None)
        if isinstance(cfg_val, bool):
            return cfg_val
        if isinstance(cfg_val, str) and cfg_val.strip():
            lowered = cfg_val.strip().lower()
            if lowered in ("1", "true", "yes", "on"):
                return True
            if lowered in ("0", "false", "no", "off"):
                return False
        ng = self.data_config().get("nuance_gate")
        if isinstance(ng, dict) and isinstance(ng.get("quiet_by_default_while_unaddressed"), bool):
            return ng["quiet_by_default_while_unaddressed"]
        return True

    @property
    def conversation_window_ms(self) -> int:
        if self._session_conv_window_ms is not None:
            return self._session_conv_window_ms
        env_ms = _parse_int_env("XDIVE_LIVE_DESK_CONVERSATION_WINDOW_MS")
        if env_ms is not None:
            return env_ms
        cfg_ms = getattr(self.cfg, "live_desk_conversation_window_ms", None)
        if isinstance(cfg_ms, int) and not isinstance(cfg_ms, bool) and cfg_ms > 0:
            return cfg_ms
        ng = self.data_config().get("nuance_gate")
        if isinstance(ng, dict) and isinstance(ng.get("conversation_window_ms"), int):
            return max(0, ng["conversation_window_ms"])
        return DEFAULT_CONVERSATION_WINDOW_MS

    @property
    def quiet_surfaces(self) -> frozenset[str]:
        ng = self.data_config().get("nuance_gate")
        raw = ng.get("quiet_surfaces") if isinstance(ng, dict) else None
        if isinstance(raw, list):
            return frozenset(str(x).strip().lower() for x in raw if str(x or "").strip())
        return frozenset({"livestream", "ambient", "live_desk", "desk"})

    def register_effect(self, name: str, fn: EffectHandler) -> None:
        """Register an effect handler scoped to this LiveDesk instance."""
        clean = str(name or "").strip()
        if not clean:
            raise ValueError("effect name must be non-empty")
        if not callable(fn):
            raise TypeError(f"effect handler for {clean!r} must be callable")
        self._local_handlers[clean] = fn

    def add_rule(
        self,
        *,
        pattern: str,
        effect: str,
        modality: str | None = None,
        should_wake: bool = True,
        reason: str | None = None,
    ) -> None:
        """Add an open DATA-shaped custom rule mapping a regex/modality to any registered effect."""
        self._extra_rules.append(
            {
                "pattern": pattern,
                "effect": str(effect).strip(),
                "modality": str(modality).strip() if modality else None,
                "should_wake": bool(should_wake),
                "reason": reason or f"custom_rule:{effect}",
            }
        )

    def _now_ms(self) -> int:
        return self.ring._now_ms()

    def conversation_active(self, now_ms: int | None = None) -> tuple[bool, str | None, int]:
        """Return `(active, actor, remaining_ms)` strictly on the monotonic clock."""
        if self._conv_last_ms is None:
            return False, None, 0
        now = self._now_ms() if now_ms is None else int(now_ms)
        window = self.conversation_window_ms
        elapsed = max(0, now - self._conv_last_ms)
        if elapsed <= window:
            return True, self._conv_actor, max(0, window - elapsed)
        return False, None, 0

    def touch_conversation(self, actor: str | None = None, now_ms: int | None = None) -> None:
        """Open or refresh the monotonic conversation window."""
        now = self._now_ms() if now_ms is None else int(now_ms)
        self._conv_last_ms = now
        if actor is not None and str(actor).strip():
            self._conv_actor = str(actor).strip()

    def close_conversation(self) -> None:
        """Close the active monotonic conversation window immediately."""
        self._conv_actor = None
        self._conv_last_ms = None

    def observe(
        self,
        actor: str,
        modality: str,
        text: str,
        *,
        payload_ref: str | None = None,
        context_refs: Sequence[str] = (),
        monotonic_ms: int | None = None,
    ) -> LiveDeskEvent:
        """Record any observation directly into the hot ring buffer (zero wakes, zero cloud calls)."""
        return self.ring.append(
            actor=actor,
            modality=modality,
            text=text,
            payload_ref=payload_ref,
            context_refs=context_refs,
            monotonic_ms=monotonic_ms,
        )

    def recent_context(
        self,
        window_ms: int | None = None,
        *,
        modalities: Iterable[str] | None = None,
        max_items: int | None = None,
        max_chars: int | None = None,
        exclude_seq: int | None = None,
    ) -> dict[str, Any]:
        return self.ring.recent_context(
            window_ms=window_ms,
            modalities=modalities,
            max_items=self._attach_max_items if max_items is None else max_items,
            max_chars=self._attach_max_chars if max_chars is None else max_chars,
            exclude_seq=exclude_seq,
        )

    @staticmethod
    def format_with_context(text: str, hot_context: dict[str, Any] | None) -> str:
        """Attach compact rolling-window context to an outgoing command when prior events exist."""
        clean_text = str(text or "").strip()
        if not isinstance(hot_context, dict):
            return clean_text
        summary = str(hot_context.get("summary") or "").strip()
        count = int(hot_context.get("count") or 0)
        if not summary or count <= 0:
            return clean_text
        window_s = max(1, int(hot_context.get("window_ms", DEFAULT_WINDOW_MS)) // 1000)
        if window_s >= 60 and window_s % 60 == 0:
            window_label = f"last {window_s // 60}m"
        else:
            window_label = f"last {window_s}s"
        return (
            f"[live-desk context ({window_label}, {count} events)]\n"
            f"{summary}\n"
            f"[/live-desk context]\n\n"
            f"{clean_text}"
        )

    def evaluate(
        self,
        text: str,
        *,
        modality: str = "voice",
        actor: str = "person",
        source: str = "live",
        addressed_actor: str | None = None,
        known_actors: Sequence[str] = (),
        worker_busy: bool = False,
        supports_steer: bool = False,
        quiet_by_default: bool | None = None,
        payload_ref: str | None = None,
        context_refs: Sequence[str] = (),
        record: bool = True,
        attach_window_ms: int | None = None,
    ) -> NuanceDecision:
        """Classify an incoming multimodal event locally with zero cloud calls."""
        data = self.data_config()
        ng = data.get("nuance_gate") if isinstance(data.get("nuance_gate"), dict) else {}
        effects = data.get("effects") if isinstance(data.get("effects"), dict) else {}

        eff_unaddressed = str(effects.get("unaddressed") or "stay_quiet")
        eff_addressed = str(effects.get("addressed") or "act_now")
        eff_conversation = str(effects.get("conversation") or eff_addressed)
        eff_steer = str(effects.get("steer") or "steer_worker")
        eff_busy = str(effects.get("busy") or "coalesce_pending")
        eff_cancel = str(effects.get("cancel") or "cancel_worker")
        eff_hand_out = str(effects.get("hand_out") or "hand_out_worker")

        clean_modality = str(modality or "voice").strip() or "voice"
        clean_source = str(source or "live").strip().lower() or "live"
        clean_text = str(text or "").strip()

        if record:
            ev = self.ring.append(
                actor=actor,
                modality=clean_modality,
                text=clean_text,
                payload_ref=payload_ref,
                context_refs=context_refs,
            )
        else:
            ev = LiveDeskEvent(
                seq=self.ring._seq,
                monotonic_ms=self._now_ms(),
                actor=str(actor or "person"),
                modality=clean_modality,
                text=clean_text,
                payload_ref=payload_ref,
                context_refs=tuple(context_refs or ()),
            )

        now_ms = ev.monotonic_ms
        conv_active, conv_actor, conv_rem_ms = self.conversation_active(now_ms)
        addressed = (
            str(addressed_actor).strip()
            if isinstance(addressed_actor, str) and addressed_actor.strip()
            else _match_actor_name(clean_text, known_actors)
        )

        ctx_ref_re = turn_router.compiled_union_pattern(ng.get("context_reference_patterns") or ())
        references_prior = bool(clean_text and ctx_ref_re.search(clean_text))

        # 1. Open DATA custom rules (zero router code changes needed to add new effects!)
        data_rules = data.get("custom_rules") if isinstance(data.get("custom_rules"), list) else []
        for rule in (*self._extra_rules, *data_rules):
            if not isinstance(rule, dict):
                continue
            r_effect = str(rule.get("effect") or "").strip()
            r_pattern = str(rule.get("pattern") or "").strip()
            r_mod = str(rule.get("modality") or "").strip()
            if not r_effect or not r_pattern:
                continue
            if r_mod and r_mod != clean_modality:
                continue
            if turn_router.compiled_union_pattern([r_pattern]).search(clean_text):
                hot_ctx = self.recent_context(window_ms=attach_window_ms, exclude_seq=ev.seq if record else None)
                should_wake = bool(rule.get("should_wake", r_effect != eff_unaddressed))
                if should_wake:
                    self.touch_conversation(addressed or conv_actor, now_ms)
                decision = NuanceDecision(
                    effect=r_effect,
                    reason=str(rule.get("reason") or f"custom_rule:{r_effect}"),
                    event=ev,
                    addressed_actor=addressed or conv_actor,
                    conversation_active=should_wake or conv_active,
                    conversation_remaining_ms=self.conversation_window_ms if should_wake else conv_rem_ms,
                    hot_context=hot_ctx if should_wake else None,
                    references_prior_context=references_prior,
                    should_wake=should_wake,
                )
                self.last_decision = decision
                return decision

        # 2. Cancel / stop phrases always take effect immediately and close the conversation window.
        cancel_re = turn_router.compiled_union_pattern(ng.get("cancel_patterns") or ())
        if clean_text and cancel_re.search(clean_text):
            self.close_conversation()
            decision = NuanceDecision(
                effect=eff_cancel,
                reason="cancel_phrase",
                event=ev,
                addressed_actor=addressed or conv_actor,
                conversation_active=False,
                conversation_remaining_ms=0,
                hot_context=None,
                references_prior_context=False,
                should_wake=True,
            )
            self.last_decision = decision
            return decision

        # 3. Hand-out syntax always dispatches to `hand_out_worker`.
        hand_out_re = turn_router.compiled_union_pattern(ng.get("hand_out_patterns") or ())
        if clean_text and hand_out_re.search(clean_text):
            hot_ctx = self.recent_context(window_ms=attach_window_ms, exclude_seq=ev.seq if record else None)
            self.touch_conversation(addressed or conv_actor, now_ms)
            decision = NuanceDecision(
                effect=eff_hand_out,
                reason="hand_out",
                event=ev,
                addressed_actor=addressed,
                conversation_active=True,
                conversation_remaining_ms=self.conversation_window_ms,
                hot_context=hot_ctx,
                references_prior_context=references_prior,
                should_wake=True,
            )
            self.last_decision = decision
            return decision

        always_active = {
            str(m).strip() for m in (ng.get("always_active_modalities") or ("typed", "mouse_mark", "file_drop"))
        }
        explicit_sources = {
            str(s).strip().lower()
            for s in (ng.get("explicit_sources") or ("push_to_talk", "ptt", "typed", "gesture", "control"))
        }
        monologue_re = turn_router.compiled_union_pattern(ng.get("monologue_patterns") or ())

        explicit_trigger = (
            clean_modality in always_active
            or clean_source in explicit_sources
            or addressed is not None
        )

        eff_quiet = (
            self.quiet_by_default_while_unaddressed if quiet_by_default is None else bool(quiet_by_default)
        )

        # 4. First-class `stay_quiet` gate: unaddressed ambient/monologue speech outside an active
        #    monotonic conversation window is kept ONLY in the hot ring buffer (0 wakes, 0 cloud calls!).
        if not explicit_trigger and not conv_active:
            if eff_quiet or (clean_text and monologue_re.search(clean_text)):
                reason = "monologue_cue" if (clean_text and monologue_re.search(clean_text)) else "unaddressed_ambient"
                decision = NuanceDecision(
                    effect=eff_unaddressed,
                    reason=reason,
                    event=ev,
                    addressed_actor=None,
                    conversation_active=False,
                    conversation_remaining_ms=0,
                    hot_context=None,
                    references_prior_context=references_prior,
                    should_wake=False,
                )
                self.last_decision = decision
                return decision

        # 5. Active trigger (explicit address, modality, source, or inside monotonic conversation window).
        target_actor = addressed or conv_actor
        self.touch_conversation(target_actor, now_ms)
        hot_ctx = self.recent_context(window_ms=attach_window_ms, exclude_seq=ev.seq if record else None)

        if worker_busy and supports_steer:
            chosen_effect = eff_steer
            reason = "busy_worker_steer"
        elif worker_busy:
            chosen_effect = eff_busy
            reason = "busy_worker_coalesce"
        elif addressed is not None:
            chosen_effect = eff_addressed
            reason = "addressed_by_name"
        elif clean_modality in always_active:
            chosen_effect = eff_addressed
            reason = f"explicit_modality:{clean_modality}"
        elif clean_source in explicit_sources:
            chosen_effect = eff_addressed
            reason = f"explicit_source:{clean_source}"
        elif conv_active:
            chosen_effect = eff_conversation
            reason = "conversation_window"
        else:
            chosen_effect = eff_addressed
            reason = "open_listening"

        decision = NuanceDecision(
            effect=chosen_effect,
            reason=reason,
            event=ev,
            addressed_actor=target_actor,
            conversation_active=True,
            conversation_remaining_ms=self.conversation_window_ms,
            hot_context=hot_ctx,
            references_prior_context=references_prior,
            should_wake=chosen_effect != eff_unaddressed,
        )
        self.last_decision = decision
        return decision

    def dispatch(self, decision: NuanceDecision, *, context: dict[str, Any] | None = None) -> Any:
        """Execute the registered handler for `decision.effect` (local registry overrides global)."""
        handler = self._local_handlers.get(decision.effect) or get_effect_handler(decision.effect)
        if handler is None:
            raise KeyError(f"no Live Desk effect handler registered for {decision.effect!r}")
        self.effect_counts[decision.effect] = self.effect_counts.get(decision.effect, 0) + 1
        return handler(decision, context if context is not None else {})

    def handle_event(
        self,
        text: str,
        *,
        context: dict[str, Any] | None = None,
        **evaluate_kwargs: Any,
    ) -> tuple[NuanceDecision, Any]:
        """Evaluate and immediately dispatch through the open effect registry."""
        decision = self.evaluate(text, **evaluate_kwargs)
        result = self.dispatch(decision, context=context)
        return decision, result

    def status(self) -> dict[str, Any]:
        active, conv_actor, rem_ms = self.conversation_active()
        return {
            "quiet_by_default_while_unaddressed": self.quiet_by_default_while_unaddressed,
            "conversation_window_ms": self.conversation_window_ms,
            "conversation_active": active,
            "conversation_actor": conv_actor,
            "conversation_remaining_ms": rem_ms,
            "ring": self.ring.stats(),
            "registered_effects": sorted(set(_EFFECT_HANDLERS) | set(self._local_handlers)),
            "effect_counts": dict(self.effect_counts),
            "last_effect": self.last_decision.effect if self.last_decision is not None else None,
        }
