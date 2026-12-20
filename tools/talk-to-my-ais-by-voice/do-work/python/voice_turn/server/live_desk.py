"""Live Desk: bounded multimodal hot ring buffer + pluggable fail-closed nuance gate.

Work Package 1 (Pattern 30 + Pattern 63):
  O(hot working set) bounded append-only ring buffer holding recent events across ANY open
  modality string (`voice`, `typed`, `screen_delta`, `mouse_mark`, `file_drop`, or custom
  DATA modalities — zero closed enums). Zero cloud writes on ambient observations.

Work Package 2 (Pattern 81 + Pattern 110 + Pattern 67):
  DATA-driven (`read-data/live-desk.json`) local-first nuance gate with an open effect
  registry (`stay_quiet`, `act_now`, `steer_worker`, `cancel_worker`, `hand_out_worker`,
  `coalesce_pending`, extensible at runtime via `register_effect(name, fn)`), monotonic
  conversation window (`time.monotonic_ns()` — immune to wall-clock rollback), and compact
  hot-context attachment on explicit triggers.

Work Package 3 (L078 Pluggable `nuance_scorers` + `proactive_triggers`):
  Open DATA-driven scorer chain (`rules_fastpath`, optional `onnx_speaker_verify`,
  optional `http_or_local_classifier`, plus runtime `register_nuance_scorer()`).
  Zero hardcoded model names, thresholds, abstain bands, timeouts, or closed enums in Python.
  Fail-closed by default: scorer crash / timeout / uncertain score in `abstain_band` ->
  `stay_quiet` while still recording into HotRing + Warm FTS5 so *"act on what I just said"*
  recalls it immediately, and stamping `NuanceDecision.metadata` with
  `{scorer_id, model_ref, confidence, latency_ms, provenance}`.
"""

from __future__ import annotations

import asyncio
import concurrent.futures
import inspect
import json
import math
import os
import re
import time
import urllib.error
import urllib.request
from collections import deque
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterable, Sequence

from . import turn_router

_TOOL_ROOT = Path(__file__).resolve().parents[4]
_DEFAULT_DATA_PATH = _TOOL_ROOT / "read-data" / "live-desk.json"

_CFG_CACHE: tuple[str, float, dict[str, Any]] | None = None
_SCORER_EXECUTOR = concurrent.futures.ThreadPoolExecutor(
    max_workers=4,
    thread_name_prefix="live-desk-scorer",
)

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


def cosine_similarity(vec_a: Sequence[float], vec_b: Sequence[float]) -> float:
    """Pure-Python cosine similarity for speaker embeddings (zero external runtime dependency)."""
    if not vec_a or not vec_b or len(vec_a) != len(vec_b):
        raise ValueError("embedding vectors must be non-empty and of equal length")
    dot = 0.0
    norm_a = 0.0
    norm_b = 0.0
    for a, b in zip(vec_a, vec_b):
        fa = float(a)
        fb = float(b)
        dot += fa * fb
        norm_a += fa * fa
        norm_b += fb * fb
    if norm_a <= 0.0 or norm_b <= 0.0:
        return 0.0
    sim = dot / (math.sqrt(norm_a) * math.sqrt(norm_b))
    return max(-1.0, min(1.0, sim))


def _coerce_float(value: Any) -> float | None:
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        fval = float(value)
        return fval if math.isfinite(fval) else None
    if isinstance(value, str) and value.strip():
        try:
            fval = float(value.strip())
            return fval if math.isfinite(fval) else None
        except ValueError:
            return None
    return None


def _parse_band(raw: Any) -> tuple[float, float] | None:
    if isinstance(raw, (list, tuple)) and len(raw) == 2:
        low = _coerce_float(raw[0])
        high = _coerce_float(raw[1])
        if low is not None and high is not None:
            return (min(low, high), max(low, high))
    return None


def _in_band(score: float | None, band: tuple[float, float] | None) -> bool:
    if score is None or band is None:
        return False
    return band[0] <= score <= band[1]


def _make_metadata(
    *,
    scorer_id: str,
    model_ref: str,
    confidence: float,
    latency_ms: float,
    provenance: str,
    extra: dict[str, Any] | None = None,
) -> dict[str, Any]:
    meta: dict[str, Any] = {
        "scorer_id": str(scorer_id or ""),
        "model_ref": str(model_ref or ""),
        "confidence": round(float(confidence), 6),
        "latency_ms": round(max(0.0, float(latency_ms)), 4),
        "provenance": str(provenance or ""),
    }
    if extra:
        for k, v in extra.items():
            if k not in meta:
                meta[k] = v
    return meta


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
# Pluggable Nuance Scorer Registry (DATA-driven, fail-closed, zero hardcoded models)
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class ScorerInput:
    """Normalized feature bundle passed to every nuance scorer in the DATA chain."""

    text: str
    modality: str
    actor: str
    source: str
    surface: str | None
    addressed_actor: str | None
    known_actors: tuple[str, ...]
    conversation_active: bool
    conversation_actor: str | None
    conversation_remaining_ms: int
    quiet_by_default: bool
    explicit_trigger: bool
    references_prior_context: bool
    obs_live: bool
    camera_gaze: str | None
    speaker_similarity: float | None
    speaker_embedding: tuple[float, ...] | None
    enrolled_embedding: tuple[float, ...] | None
    recent_events_count: int
    event: LiveDeskEvent
    features: dict[str, Any]
    scorer_config: dict[str, Any]
    desk_config: dict[str, Any]
    ring: HotRingBuffer | None = None

    def feature_payload(self, allowed_fields: Sequence[str] | None = None) -> dict[str, Any]:
        """Serialize JSON-safe features for HTTP or local classifiers."""
        full: dict[str, Any] = {
            "text": self.text,
            "modality": self.modality,
            "actor": self.actor,
            "source": self.source,
            "surface": self.surface,
            "addressed_actor": self.addressed_actor,
            "conversation_active": self.conversation_active,
            "conversation_actor": self.conversation_actor,
            "conversation_remaining_ms": self.conversation_remaining_ms,
            "quiet_by_default": self.quiet_by_default,
            "explicit_trigger": self.explicit_trigger,
            "references_prior_context": self.references_prior_context,
            "obs_live": self.obs_live,
            "camera_gaze": self.camera_gaze,
            "recent_events_count": self.recent_events_count,
        }
        if self.features:
            for k, v in self.features.items():
                if k not in full and isinstance(v, (str, int, float, bool, list, dict, type(None))):
                    full[k] = v
        if allowed_fields:
            return {k: full.get(k) for k in allowed_fields if k in full}
        return full


@dataclass
class ScorerResult:
    """Structured output returned by any nuance scorer (or normalized from a dict)."""

    scorer_id: str = ""
    model_ref: str = ""
    probs: dict[str, float] = field(default_factory=dict)
    confidence: float | None = None
    verdict: str | None = None  # "wake", "stay_quiet", "abstain", "pass", "reject", or open effect name
    effect: str | None = None
    reason: str = ""
    latency_ms: float = 0.0
    provenance: str = ""
    speaker_similarity: float | None = None
    short_circuit: bool = False
    extra: dict[str, Any] = field(default_factory=dict)


NuanceScorerFn = Callable[[ScorerInput], Any]


@dataclass
class _RegisteredScorer:
    name: str
    fn: NuanceScorerFn
    spec: dict[str, Any] = field(default_factory=dict)
    enabled: bool = True
    order: int | None = None


_SCORER_KINDS: dict[str, NuanceScorerFn] = {}
_GLOBAL_SCORERS: dict[str, _RegisteredScorer] = {}


def register_scorer_kind(kind: str, fn: NuanceScorerFn) -> None:
    """Register a reusable scorer engine kind referenced by DATA `nuance_scorers.chain[].kind`."""
    clean = str(kind or "").strip()
    if not clean:
        raise ValueError("scorer kind must be non-empty")
    if not callable(fn):
        raise TypeError(f"scorer kind handler for {clean!r} must be callable")
    _SCORER_KINDS[clean] = fn


def register_nuance_scorer(
    name: str,
    fn: NuanceScorerFn,
    *,
    spec: dict[str, Any] | None = None,
    enabled: bool = True,
    order: int | None = None,
) -> None:
    """Register (or replace) a pluggable nuance scorer globally at runtime without code changes."""
    clean = str(name or "").strip()
    if not clean:
        raise ValueError("scorer name must be non-empty")
    if not callable(fn):
        raise TypeError(f"nuance scorer {clean!r} must be callable")
    _GLOBAL_SCORERS[clean] = _RegisteredScorer(
        name=clean,
        fn=fn,
        spec=dict(spec) if isinstance(spec, dict) else {},
        enabled=bool(enabled),
        order=order,
    )


def unregister_nuance_scorer(name: str) -> NuanceScorerFn | None:
    """Remove a globally registered nuance scorer (mainly for test cleanup)."""
    removed = _GLOBAL_SCORERS.pop(str(name or "").strip(), None)
    return removed.fn if removed is not None else None


def get_nuance_scorer(name: str) -> NuanceScorerFn | None:
    clean = str(name or "").strip()
    reg = _GLOBAL_SCORERS.get(clean)
    if reg is not None:
        return reg.fn
    return _SCORER_KINDS.get(clean)


def list_nuance_scorers() -> tuple[str, ...]:
    return tuple(sorted(set(_SCORER_KINDS) | set(_GLOBAL_SCORERS)))


def _extract_label_probs(
    raw: Any,
    *,
    addressed_labels: set[str],
    monologue_labels: set[str],
) -> tuple[dict[str, float], float | None, float | None]:
    """Normalize heterogeneous classifier outputs (3-prob dicts/lists, binary probs, label+score) using DATA labels."""
    probs: dict[str, float] = {}

    if isinstance(raw, list):
        if raw and all(isinstance(item, dict) and "label" in item and "score" in item for item in raw):
            for item in raw:
                lbl = str(item.get("label") or "").strip().lower()
                val = _coerce_float(item.get("score"))
                if lbl and val is not None:
                    probs[lbl] = val
        elif len(raw) >= 2 and all(_coerce_float(v) is not None for v in raw):
            vals = [_coerce_float(v) or 0.0 for v in raw]
            probs["addressed"] = vals[0]
            probs["monologue_or_camera"] = vals[1]
            if len(vals) >= 3:
                probs["background"] = vals[2]
    elif isinstance(raw, dict):
        nested_probs = raw.get("probs")
        if isinstance(nested_probs, (dict, list)):
            sub_probs, p_addr, p_mono = _extract_label_probs(
                nested_probs,
                addressed_labels=addressed_labels,
                monologue_labels=monologue_labels,
            )
            probs.update(sub_probs)
            if p_addr is not None or p_mono is not None:
                return probs, p_addr, p_mono

        if "label" in raw and "score" in raw:
            lbl = str(raw.get("label") or "").strip().lower()
            val = _coerce_float(raw.get("score"))
            if lbl and val is not None:
                probs[lbl] = val
        else:
            for k, v in raw.items():
                key_low = str(k or "").strip().lower()
                val = _coerce_float(v)
                if val is None:
                    continue
                if key_low in ("device_directed_prob", "directed_prob", "addressed_prob", "p_device_directed", "p_addressed"):
                    probs["addressed"] = val
                    probs.setdefault("monologue_or_camera", max(0.0, min(1.0, 1.0 - val)))
                elif key_low in ("monologue_prob", "monologue_or_camera_prob", "p_monologue", "p_monologue_or_camera"):
                    probs["monologue_or_camera"] = val
                elif key_low in ("background_prob", "noise_prob", "p_background", "p_noise"):
                    probs["background"] = val
                elif key_low in addressed_labels or key_low in monologue_labels:
                    probs[key_low] = val
            if not probs and "score" in raw:
                val = _coerce_float(raw.get("score"))
                if val is not None:
                    probs["addressed"] = val
                    probs["monologue_or_camera"] = max(0.0, min(1.0, 1.0 - val))

    p_addressed_candidates = [v for k, v in probs.items() if k in addressed_labels]
    p_monologue_candidates = [v for k, v in probs.items() if k in monologue_labels]
    p_addressed = max(p_addressed_candidates) if p_addressed_candidates else None
    p_monologue = max(p_monologue_candidates) if p_monologue_candidates else None
    return probs, p_addressed, p_monologue


def _rules_fastpath_scorer(inp: ScorerInput) -> ScorerResult:
    """Built-in <2ms rules + feature fastpath parameterized 100% by DATA (`live-desk.json`)."""
    scfg = inp.scorer_config
    dcfg = inp.desk_config
    ng = dcfg.get("nuance_gate") if isinstance(dcfg.get("nuance_gate"), dict) else {}
    feats = scfg.get("features") if isinstance(scfg.get("features"), dict) else {}
    pt_cfg = dcfg.get("proactive_triggers") if isinstance(dcfg.get("proactive_triggers"), dict) else {}

    model_ref = str(scfg.get("model_ref") or "")
    scorer_id = str(scfg.get("id") or "rules_fastpath")

    lens_values = {
        str(x).strip().lower()
        for x in (feats.get("camera_gaze_lens_values") or ())
        if str(x or "").strip()
    }
    gaze_norm = str(inp.camera_gaze or "").strip().lower()
    gaze_is_lens = bool(gaze_norm and gaze_norm in lens_values)
    livestream_mode = bool(inp.obs_live or gaze_is_lens)

    monologue_re = turn_router.compiled_union_pattern(ng.get("monologue_patterns") or ())
    is_monologue_text = bool(inp.text and monologue_re.search(inp.text))

    direct_cmd_re = turn_router.compiled_union_pattern(feats.get("direct_command_patterns") or ())
    is_direct_cmd = bool(inp.text and direct_cmd_re.search(inp.text))

    always_active = {str(m).strip() for m in (ng.get("always_active_modalities") or ()) if str(m or "").strip()}
    explicit_sources = {
        str(s).strip().lower() for s in (ng.get("explicit_sources") or ()) if str(s or "").strip()
    }

    score_addressed_name = _coerce_float(feats.get("addressed_by_name_score"))
    score_explicit_mod = _coerce_float(feats.get("explicit_modality_score"))
    score_explicit_src = _coerce_float(feats.get("explicit_source_score"))
    score_direct_cmd = _coerce_float(feats.get("direct_command_score"))
    score_conv = _coerce_float(feats.get("conversation_window_score"))
    score_open = _coerce_float(feats.get("open_listening_score"))
    score_obs_mono = _coerce_float(feats.get("obs_live_monologue_score"))
    score_gaze_mono = _coerce_float(feats.get("camera_gaze_lens_monologue_score"))
    score_pattern_mono = _coerce_float(feats.get("monologue_pattern_score"))
    score_unaddr_mono = _coerce_float(feats.get("unaddressed_ambient_monologue_score"))
    bonus_combined = _coerce_float(feats.get("livestream_combined_bonus")) or 0.0
    max_mono = _coerce_float(feats.get("max_monologue_score")) or 0.99

    # 1. Explicit trigger (addressed by name, always-active modality, or explicit source such as PTT/typed)
    if inp.addressed_actor is not None:
        conf = score_addressed_name if score_addressed_name is not None else 1.0
        return ScorerResult(
            scorer_id=scorer_id,
            model_ref=model_ref,
            probs={"addressed": conf, "monologue_or_camera": round(max(0.0, 1.0 - conf), 4)},
            confidence=conf,
            verdict="wake",
            reason="addressed_by_name",
            provenance=f"{scorer_id}:addressed_by_name",
        )
    if inp.modality in always_active:
        conf = score_explicit_mod if score_explicit_mod is not None else 1.0
        return ScorerResult(
            scorer_id=scorer_id,
            model_ref=model_ref,
            probs={"addressed": conf, "monologue_or_camera": round(max(0.0, 1.0 - conf), 4)},
            confidence=conf,
            verdict="wake",
            reason=f"explicit_modality:{inp.modality}",
            provenance=f"{scorer_id}:explicit_modality",
        )
    if inp.source in explicit_sources:
        conf = score_explicit_src if score_explicit_src is not None else 1.0
        return ScorerResult(
            scorer_id=scorer_id,
            model_ref=model_ref,
            probs={"addressed": conf, "monologue_or_camera": round(max(0.0, 1.0 - conf), 4)},
            confidence=conf,
            verdict="wake",
            reason=f"explicit_source:{inp.source}",
            provenance=f"{scorer_id}:explicit_source",
        )

    # 2. Livestream / camera-lens flipped condition (applies EVEN INSIDE the conversation window!)
    if livestream_mode:
        direct_override = bool(scfg.get("direct_command_override_in_livestream", True))
        if direct_override and (is_direct_cmd or inp.references_prior_context) and not is_monologue_text:
            conf = score_direct_cmd if score_direct_cmd is not None else 1.0
            return ScorerResult(
                scorer_id=scorer_id,
                model_ref=model_ref,
                probs={"addressed": conf, "monologue_or_camera": round(max(0.0, 1.0 - conf), 4)},
                confidence=conf,
                verdict="wake",
                reason="direct_command_in_livestream",
                provenance=f"{scorer_id}:direct_command_in_livestream",
            )
        mono_parts: list[float] = []
        if inp.obs_live and score_obs_mono is not None:
            mono_parts.append(score_obs_mono)
        if gaze_is_lens and score_gaze_mono is not None:
            mono_parts.append(score_gaze_mono)
        if is_monologue_text and score_pattern_mono is not None:
            mono_parts.append(score_pattern_mono)
        mono_score = max(mono_parts) if mono_parts else 0.0
        if len(mono_parts) >= 2:
            mono_score = min(max_mono, mono_score + bonus_combined)
        reason = (
            "livestream_camera_monologue"
            if (inp.obs_live and gaze_is_lens)
            else ("camera_gaze_lens_monologue" if gaze_is_lens else "obs_live_monologue")
        )
        return ScorerResult(
            scorer_id=scorer_id,
            model_ref=model_ref,
            probs={"monologue_or_camera": round(mono_score, 4), "addressed": round(max(0.0, 1.0 - mono_score), 4)},
            confidence=mono_score,
            verdict="stay_quiet",
            reason=reason,
            provenance=f"{scorer_id}:{reason}",
            short_circuit=bool(scfg.get("short_circuit_on_monologue", True)),
        )

    # 3. Explicit monologue text cue (e.g. "chat, ...", "thinking out loud") suppresses even inside conv window
    if is_monologue_text:
        mono_score = score_pattern_mono if score_pattern_mono is not None else 1.0
        return ScorerResult(
            scorer_id=scorer_id,
            model_ref=model_ref,
            probs={"monologue_or_camera": round(mono_score, 4), "addressed": round(max(0.0, 1.0 - mono_score), 4)},
            confidence=mono_score,
            verdict="stay_quiet",
            reason="monologue_cue",
            provenance=f"{scorer_id}:monologue_cue",
            short_circuit=bool(scfg.get("short_circuit_on_monologue", True)),
        )

    # 4. Screen-delta + voice co-occurrence proactive trigger (when outside conv window & quiet_by_default)
    if not inp.conversation_active and inp.quiet_by_default and pt_cfg.get("enabled", False):
        co_cfg = pt_cfg.get("screen_delta_voice_cooccurrence")
        if isinstance(co_cfg, dict) and co_cfg.get("enabled", False) and inp.ring is not None:
            voice_mods = {str(m).strip() for m in (co_cfg.get("voice_modalities") or ())}
            screen_mods = [str(m).strip() for m in (co_cfg.get("screen_modalities") or ()) if str(m or "").strip()]
            co_win = int(co_cfg.get("cooccurrence_window_ms") or 0)
            min_chars = int(co_cfg.get("min_voice_chars") or 0)
            deictic_re = turn_router.compiled_union_pattern(co_cfg.get("deictic_patterns") or ())
            if (
                (not voice_mods or inp.modality in voice_mods)
                and screen_mods
                and co_win > 0
                and len(inp.text) >= min_chars
                and (not (co_cfg.get("deictic_patterns") or ()) or bool(deictic_re.search(inp.text)))
            ):
                recent_screens = inp.ring.recent_events(
                    window_ms=co_win,
                    modalities=screen_mods,
                    exclude_seq=inp.event.seq,
                )
                if recent_screens:
                    conf = _coerce_float(co_cfg.get("confidence"))
                    eff = str(co_cfg.get("effect") or pt_cfg.get("default_effect") or "act_now")
                    return ScorerResult(
                        scorer_id=f"{scorer_id}:proactive_cooccurrence",
                        model_ref=str(pt_cfg.get("model_ref") or model_ref),
                        probs={"addressed": conf if conf is not None else 1.0},
                        confidence=conf if conf is not None else 1.0,
                        verdict="wake" if co_cfg.get("should_wake", True) else "stay_quiet",
                        effect=eff,
                        reason=str(co_cfg.get("reason") or "proactive:screen_delta_voice_cooccurrence"),
                        provenance="proactive_trigger:screen_delta_voice_cooccurrence",
                        extra={"screen_event_seq": recent_screens[-1].seq},
                    )

    # 5. Unaddressed ambient outside conversation window when quiet_by_default is True
    if not inp.conversation_active and inp.quiet_by_default:
        mono_score = score_unaddr_mono if score_unaddr_mono is not None else 1.0
        return ScorerResult(
            scorer_id=scorer_id,
            model_ref=model_ref,
            probs={"monologue_or_camera": round(mono_score, 4), "addressed": round(max(0.0, 1.0 - mono_score), 4)},
            confidence=mono_score,
            verdict="stay_quiet",
            reason="unaddressed_ambient",
            provenance=f"{scorer_id}:unaddressed_ambient",
        )

    # 6. Inside monotonic conversation window
    if inp.conversation_active:
        conf = score_conv if score_conv is not None else 1.0
        return ScorerResult(
            scorer_id=scorer_id,
            model_ref=model_ref,
            probs={"addressed": conf, "monologue_or_camera": round(max(0.0, 1.0 - conf), 4)},
            confidence=conf,
            verdict="wake",
            reason="conversation_window",
            provenance=f"{scorer_id}:conversation_window",
        )

    # 7. Open listening (quiet_by_default=False)
    conf = score_open if score_open is not None else 1.0
    return ScorerResult(
        scorer_id=scorer_id,
        model_ref=model_ref,
        probs={"addressed": conf, "monologue_or_camera": round(max(0.0, 1.0 - conf), 4)},
        confidence=conf,
        verdict="wake",
        reason="open_listening",
        provenance=f"{scorer_id}:open_listening",
    )


_SPEAKER_SESS_CACHE: dict[str, Any] = {}
_TAINT_PROPAGATION_KEYS = ("taint", "taint_sources", "speaker_verified", "speaker_similarity")


def _resolve_speaker_model_path(raw_path: str) -> str:
    clean = str(raw_path or "").strip()
    if not clean:
        return ""
    p = Path(clean).expanduser()
    if p.is_absolute():
        return str(p)
    tool_root = Path(__file__).resolve().parents[4]
    candidate = (tool_root / p).resolve()
    return str(candidate)


def _get_speaker_onnx_session(model_path: str) -> Any:
    """Decide-Once module cache for WeSpeaker ONNX InferenceSession (avoids ~40ms/turn init)."""
    sess = _SPEAKER_SESS_CACHE.get(model_path)
    if sess is None:
        import onnxruntime as ort  # type: ignore[import-not-found]

        sess = ort.InferenceSession(model_path, providers=["CPUExecutionProvider"])
        _SPEAKER_SESS_CACHE[model_path] = sess
    return sess


def _onnx_speaker_verify_scorer(inp: ScorerInput) -> ScorerResult:
    """Optional speaker-ID verification scorer (e.g. WeSpeaker ONNX), 100% DATA-parameterized."""
    scfg = inp.scorer_config
    scorer_id = str(scfg.get("id") or "onnx_speaker_verify")
    model_ref = str(scfg.get("model_ref") or "")

    applies_mods = {str(m).strip() for m in (scfg.get("applies_to_modalities") or ()) if str(m or "").strip()}
    if applies_mods and inp.modality not in applies_mods:
        return ScorerResult(
            scorer_id=scorer_id,
            model_ref=model_ref,
            confidence=1.0,
            verdict="pass",
            reason="modality_not_applicable",
            provenance=f"{scorer_id}:skipped_modality",
        )

    sim = inp.speaker_similarity
    if sim is None and isinstance(inp.features, dict):
        sim = _coerce_float(inp.features.get("speaker_similarity"))
    if sim is None and inp.speaker_embedding is not None and inp.enrolled_embedding is not None:
        sim = cosine_similarity(inp.speaker_embedding, inp.enrolled_embedding)
    if sim is None and isinstance(inp.features, dict):
        emb = inp.features.get("speaker_embedding")
        enr = inp.features.get("enrolled_embedding")
        if isinstance(emb, (list, tuple)) and isinstance(enr, (list, tuple)):
            sim = cosine_similarity(emb, enr)

    # Optional ONNX runtime hook when local_model_path + audio_features are supplied
    if sim is None:
        resolved_model_path = _resolve_speaker_model_path(str(scfg.get("local_model_path") or ""))
        audio_feats = inp.features.get("audio_features") if isinstance(inp.features, dict) else None
        if resolved_model_path and Path(resolved_model_path).is_file() and audio_feats is not None and inp.enrolled_embedding is not None:
            sess = _get_speaker_onnx_session(resolved_model_path)
            input_name = sess.get_inputs()[0].name
            out = sess.run(None, {input_name: audio_feats})
            vec = list(out[0][0]) if out and len(out[0]) else []
            sim = cosine_similarity(vec, inp.enrolled_embedding)

    if sim is None:
        on_missing = str(scfg.get("on_missing_voiceprint") or scfg.get("fallback") or "pass").strip().lower()
        if on_missing == "tag_untrusted":
            return ScorerResult(
                scorer_id=scorer_id,
                model_ref=model_ref,
                confidence=1.0,
                verdict="pass",
                reason="missing_voiceprint_tag_untrusted",
                provenance=f"{scorer_id}:tag_untrusted",
                extra={
                    "taint": "untrusted_data",
                    "taint_sources": ["ambient_audio"],
                    "speaker_verified": False,
                },
            )
        if on_missing == "pass":
            return ScorerResult(
                scorer_id=scorer_id,
                model_ref=model_ref,
                confidence=1.0,
                verdict="pass",
                reason="missing_voiceprint_pass",
                provenance=f"{scorer_id}:missing_voiceprint_pass",
            )
        return ScorerResult(
            scorer_id=scorer_id,
            model_ref=model_ref,
            confidence=0.0,
            verdict="stay_quiet",
            effect=str(scfg.get("reject_effect") or scfg.get("fallback") or "stay_quiet"),
            reason="missing_voiceprint_fail_closed",
            provenance="fail_closed:missing_voiceprint",
            extra={
                "taint": "untrusted_data",
                "taint_sources": ["ambient_audio"],
                "speaker_verified": False,
            },
        )

    min_sim = _coerce_float(scfg.get("min_similarity"))
    band = _parse_band(scfg.get("abstain_band"))
    reject_eff = str(scfg.get("reject_effect") or scfg.get("fallback") or "stay_quiet")

    if min_sim is not None and sim >= min_sim:
        return ScorerResult(
            scorer_id=scorer_id,
            model_ref=model_ref,
            confidence=sim,
            speaker_similarity=sim,
            verdict="pass",
            reason="speaker_verified",
            provenance=f"{scorer_id}:verified",
            extra={
                "taint": "trusted_speaker",
                "speaker_verified": True,
                "speaker_similarity": sim,
            },
        )
    if band is not None and band[0] <= sim < (min_sim if min_sim is not None else band[1]):
        return ScorerResult(
            scorer_id=scorer_id,
            model_ref=model_ref,
            confidence=sim,
            speaker_similarity=sim,
            verdict="abstain",
            effect=reject_eff,
            reason="speaker_id_abstain",
            provenance="fail_closed:abstain_band",
            extra={
                "taint": "untrusted_data",
                "taint_sources": ["ambient_audio"],
                "speaker_verified": False,
                "speaker_similarity": sim,
            },
        )
    return ScorerResult(
        scorer_id=scorer_id,
        model_ref=model_ref,
        confidence=sim,
        speaker_similarity=sim,
        verdict="reject",
        effect=reject_eff,
        reason="speaker_id_rejected",
        provenance=f"{scorer_id}:rejected",
        extra={
            "taint": "untrusted_data",
            "taint_sources": ["ambient_audio"],
            "speaker_verified": False,
            "speaker_similarity": sim,
        },
    )


def _http_or_local_classifier_scorer(inp: ScorerInput) -> ScorerResult:
    """Optional HTTP or local classifier scorer supporting multi-class / binary / BERT schemas via DATA."""
    scfg = inp.scorer_config
    scorer_id = str(scfg.get("id") or "http_or_local_classifier")
    model_ref = str(scfg.get("model_ref") or "")
    schema = str(scfg.get("schema") or "generic_probs").strip()

    ns_cfg = inp.desk_config.get("nuance_scorers") if isinstance(inp.desk_config.get("nuance_scorers"), dict) else {}
    addressed_labels = {
        str(x).strip().lower() for x in (ns_cfg.get("addressed_class_labels") or ()) if str(x or "").strip()
    }
    monologue_labels = {
        str(x).strip().lower() for x in (ns_cfg.get("monologue_class_labels") or ()) if str(x or "").strip()
    }

    raw_response: Any = None
    # 1. Pre-computed offline response in features (or injected callable for local inference)
    if isinstance(inp.features, dict):
        if "classifier_response" in inp.features and inp.features["classifier_response"] is not None:
            raw_response = inp.features["classifier_response"]
        elif callable(inp.features.get("classifier_fn")):
            payload = inp.feature_payload(scfg.get("feature_inputs"))
            raw_response = inp.features["classifier_fn"](payload)

    # 2. HTTP endpoint call when endpoint_url is configured in DATA
    if raw_response is None:
        endpoint = str(scfg.get("endpoint_url") or "").strip()
        if endpoint:
            timeout_ms = _coerce_float(scfg.get("timeout_ms")) or _coerce_float(ns_cfg.get("default_timeout_ms")) or 150.0
            payload = inp.feature_payload(scfg.get("feature_inputs"))
            body = json.dumps({"model_ref": model_ref, "schema": schema, "features": payload}).encode("utf-8")
            req = urllib.request.Request(
                endpoint,
                data=body,
                headers={"Content-Type": "application/json", "Accept": "application/json"},
                method="POST",
            )
            with urllib.request.urlopen(req, timeout=max(0.005, timeout_ms / 1000.0)) as resp:
                raw_response = json.loads(resp.read().decode("utf-8"))

    if raw_response is None:
        raise RuntimeError(f"{scorer_id}: no endpoint_url, local model, or classifier_response configured")

    probs, p_addressed, p_monologue = _extract_label_probs(
        raw_response,
        addressed_labels=addressed_labels,
        monologue_labels=monologue_labels,
    )
    resp_model = (
        str(raw_response.get("model_ref") or model_ref)
        if isinstance(raw_response, dict)
        else model_ref
    )
    conf_candidates = [v for v in (p_addressed, p_monologue) if v is not None]
    if not conf_candidates and probs:
        conf_candidates = list(probs.values())
    top_conf = max(conf_candidates) if conf_candidates else 0.0

    return ScorerResult(
        scorer_id=scorer_id,
        model_ref=resp_model,
        probs=probs,
        confidence=top_conf,
        reason=str(raw_response.get("reason") or "") if isinstance(raw_response, dict) else "",
        provenance=f"{scorer_id}:{schema}",
        extra={"schema": schema},
    )


register_scorer_kind("rules_fastpath", _rules_fastpath_scorer)
register_scorer_kind("onnx_speaker_verify", _onnx_speaker_verify_scorer)
register_scorer_kind("http_or_local_classifier", _http_or_local_classifier_scorer)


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
        "metadata": dict(decision.metadata),
    }


def _default_act_now(decision: NuanceDecision, context: dict[str, Any]) -> dict[str, Any]:
    dispatch_fn = context.get("dispatch")
    result = dispatch_fn(decision) if callable(dispatch_fn) else None
    return {
        "effect": decision.effect,
        "dispatched": True,
        "addressed_actor": decision.addressed_actor,
        "attached_context": decision.hot_context,
        "metadata": dict(decision.metadata),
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
        "metadata": dict(decision.metadata),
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
        "metadata": dict(decision.metadata),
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
        "metadata": dict(decision.metadata),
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
        "metadata": dict(decision.metadata),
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
    """Unified hot ring buffer + pluggable fail-closed nuance gate + open effect dispatcher."""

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
        memory_store: Any | None = None,
        warm_sink: Callable[[LiveDeskEvent, NuanceDecision], Any] | None = None,
    ) -> None:
        self.cfg = cfg
        self._explicit_config = config
        self._config_path = config_path
        self.clock_ms = clock_ms
        self._session_quiet_override: bool | None = quiet_by_default_while_unaddressed
        self._session_conv_window_ms: int | None = conversation_window_ms
        self._local_handlers: dict[str, EffectHandler] = {}
        self._local_scorers: dict[str, _RegisteredScorer] = {}
        self._extra_rules: list[dict[str, Any]] = []
        self.memory_store = memory_store
        self._warm_sink = warm_sink
        self._proactive_last_fired_ms: dict[str, int] = {}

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

        # Telemetry counters (in-memory only, zero cloud I/O)
        self.effect_counts: dict[str, int] = {}
        self.last_decision: NuanceDecision | None = None

    def data_config(self) -> dict[str, Any]:
        if isinstance(self._explicit_config, dict):
            return self._explicit_config
        return load_live_desk_config(self._config_path)

    def _effective_data_config(self) -> dict[str, Any]:
        """Return active DATA config, filling omitted top-level sections from bundled `live-desk.json`."""
        primary = self.data_config()
        if not isinstance(self._explicit_config, dict):
            return primary
        base = load_live_desk_config(self._config_path)
        if not base:
            return primary
        merged = dict(base)
        for k, v in primary.items():
            if isinstance(v, dict) and isinstance(merged.get(k), dict):
                sub = dict(merged[k])
                sub.update(v)
                merged[k] = sub
            else:
                merged[k] = v
        return merged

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
        ng = self._effective_data_config().get("nuance_gate")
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
        ng = self._effective_data_config().get("nuance_gate")
        if isinstance(ng, dict) and isinstance(ng.get("conversation_window_ms"), int):
            return max(0, ng["conversation_window_ms"])
        return DEFAULT_CONVERSATION_WINDOW_MS

    @property
    def quiet_surfaces(self) -> frozenset[str]:
        ng = self._effective_data_config().get("nuance_gate")
        raw = ng.get("quiet_surfaces") if isinstance(ng, dict) else None
        if isinstance(raw, list):
            return frozenset(str(x).strip().lower() for x in raw if str(x or "").strip())
        return frozenset()

    def register_effect(self, name: str, fn: EffectHandler) -> None:
        """Register an effect handler scoped to this LiveDesk instance."""
        clean = str(name or "").strip()
        if not clean:
            raise ValueError("effect name must be non-empty")
        if not callable(fn):
            raise TypeError(f"effect handler for {clean!r} must be callable")
        self._local_handlers[clean] = fn

    def register_nuance_scorer(
        self,
        name: str,
        fn: NuanceScorerFn,
        *,
        spec: dict[str, Any] | None = None,
        enabled: bool = True,
        order: int | None = None,
    ) -> None:
        """Register a pluggable nuance scorer scoped to this LiveDesk instance."""
        clean = str(name or "").strip()
        if not clean:
            raise ValueError("scorer name must be non-empty")
        if not callable(fn):
            raise TypeError(f"nuance scorer {clean!r} must be callable")
        self._local_scorers[clean] = _RegisteredScorer(
            name=clean,
            fn=fn,
            spec=dict(spec) if isinstance(spec, dict) else {},
            enabled=bool(enabled),
            order=order,
        )

    def unregister_nuance_scorer(self, name: str) -> NuanceScorerFn | None:
        removed = self._local_scorers.pop(str(name or "").strip(), None)
        return removed.fn if removed is not None else None

    def list_nuance_scorers(self) -> tuple[str, ...]:
        return tuple(sorted(set(_SCORER_KINDS) | set(_GLOBAL_SCORERS) | set(self._local_scorers)))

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

    def _persist_warm(self, ev: LiveDeskEvent, decision: NuanceDecision, *, persist_to_warm: bool) -> None:
        """Persist quiet/fail-closed events into Warm FTS5 (`memory_store`) so recall works immediately."""
        if not persist_to_warm or not ev.text:
            return
        if callable(self._warm_sink):
            try:
                self._warm_sink(ev, decision)
            except Exception:
                pass
        store = self.memory_store
        if store is not None and hasattr(store, "observe_turn"):
            try:
                store.observe_turn(
                    speaker=ev.actor,
                    name=decision.addressed_actor,
                    text=ev.text,
                    how=ev.modality,
                )
            except Exception:
                pass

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

    # ------------------------------------------------------------------
    # Proactive Triggers (worker events + screen-delta/voice co-occurrence)
    # ------------------------------------------------------------------

    def evaluate_proactive_trigger(
        self,
        event_kind: str,
        text: str,
        *,
        actor: str = "worker",
        obs_live: bool = False,
        camera_gaze: str | None = None,
        payload_ref: str | None = None,
        context_refs: Sequence[str] = (),
        record: bool = True,
        attach_window_ms: int | None = None,
        persist_to_warm: bool = True,
    ) -> NuanceDecision:
        """Evaluate a DATA-driven proactive worker event (`needs_input`, `failed`, `completed`, etc.)."""
        t0 = time.perf_counter()
        data = self._effective_data_config()
        pt = data.get("proactive_triggers") if isinstance(data.get("proactive_triggers"), dict) else {}
        ns = data.get("nuance_scorers") if isinstance(data.get("nuance_scorers"), dict) else {}
        ng = data.get("nuance_gate") if isinstance(data.get("nuance_gate"), dict) else {}
        effects = data.get("effects") if isinstance(data.get("effects"), dict) else {}

        eff_quiet = str(pt.get("quiet_effect") or ns.get("fail_closed_effect") or effects.get("unaddressed") or "stay_quiet")
        eff_default = str(pt.get("default_effect") or effects.get("addressed") or "act_now")
        model_ref = str(pt.get("model_ref") or "")
        clean_kind = str(event_kind or "").strip().lower()
        clean_text = str(text or "").strip()

        if record:
            ev = self.ring.append(
                actor=actor,
                modality=f"worker_event:{clean_kind}" if clean_kind else "worker_event",
                text=clean_text,
                payload_ref=payload_ref,
                context_refs=context_refs,
            )
        else:
            ev = LiveDeskEvent(
                seq=self.ring._seq,
                monotonic_ms=self._now_ms(),
                actor=str(actor or "worker"),
                modality=f"worker_event:{clean_kind}" if clean_kind else "worker_event",
                text=clean_text,
                payload_ref=payload_ref,
                context_refs=tuple(context_refs or ()),
            )

        now_ms = ev.monotonic_ms
        conv_active, conv_actor, conv_rem_ms = self.conversation_active(now_ms)
        worker_events = pt.get("worker_events") if isinstance(pt.get("worker_events"), dict) else {}
        rule = worker_events.get(clean_kind) if isinstance(worker_events.get(clean_kind), dict) else None

        if not pt.get("enabled", False) or rule is None or not rule.get("enabled", False):
            decision = NuanceDecision(
                effect=eff_quiet,
                reason=f"proactive_worker_disabled:{clean_kind}",
                event=ev,
                addressed_actor=actor,
                conversation_active=conv_active,
                conversation_remaining_ms=conv_rem_ms,
                hot_context=None,
                references_prior_context=False,
                should_wake=False,
                metadata=_make_metadata(
                    scorer_id="proactive_triggers",
                    model_ref=model_ref,
                    confidence=0.0,
                    latency_ms=(time.perf_counter() - t0) * 1000.0,
                    provenance=f"proactive_trigger:disabled:{clean_kind}",
                ),
            )
            self._persist_warm(ev, decision, persist_to_warm=persist_to_warm)
            self.last_decision = decision
            return decision

        # Respect livestream/camera monologue non-interruption when configured in DATA
        lens_values: set[str] = set()
        for entry in (ns.get("chain") or ()):
            if isinstance(entry, dict) and isinstance(entry.get("features"), dict):
                for v in (entry["features"].get("camera_gaze_lens_values") or ()):
                    if str(v or "").strip():
                        lens_values.add(str(v).strip().lower())
        gaze_is_lens = bool(camera_gaze and str(camera_gaze).strip().lower() in lens_values)
        if (obs_live or gaze_is_lens) and not bool(rule.get("interrupt_monologue", False)):
            decision = NuanceDecision(
                effect=eff_quiet,
                reason=f"proactive_worker_deferred_livestream:{clean_kind}",
                event=ev,
                addressed_actor=actor,
                conversation_active=conv_active,
                conversation_remaining_ms=conv_rem_ms,
                hot_context=None,
                references_prior_context=False,
                should_wake=False,
                metadata=_make_metadata(
                    scorer_id="proactive_triggers",
                    model_ref=model_ref,
                    confidence=_coerce_float(rule.get("confidence")) or 0.0,
                    latency_ms=(time.perf_counter() - t0) * 1000.0,
                    provenance=f"proactive_trigger:deferred_livestream:{clean_kind}",
                    extra={"priority": rule.get("priority"), "worker_event": clean_kind},
                ),
            )
            self._persist_warm(ev, decision, persist_to_warm=persist_to_warm)
            self.last_decision = decision
            return decision

        cooldown_ms = max(0, int(rule.get("cooldown_ms") or 0))
        cooldown_key = f"{clean_kind}:{actor}"
        last_ms = self._proactive_last_fired_ms.get(cooldown_key)
        if cooldown_ms > 0 and last_ms is not None and (now_ms - last_ms) < cooldown_ms:
            decision = NuanceDecision(
                effect=eff_quiet,
                reason=f"proactive_worker_cooldown:{clean_kind}",
                event=ev,
                addressed_actor=actor,
                conversation_active=conv_active,
                conversation_remaining_ms=conv_rem_ms,
                hot_context=None,
                references_prior_context=False,
                should_wake=False,
                metadata=_make_metadata(
                    scorer_id="proactive_triggers",
                    model_ref=model_ref,
                    confidence=_coerce_float(rule.get("confidence")) or 0.0,
                    latency_ms=(time.perf_counter() - t0) * 1000.0,
                    provenance=f"proactive_trigger:cooldown:{clean_kind}",
                    extra={"cooldown_ms": cooldown_ms, "worker_event": clean_kind},
                ),
            )
            self._persist_warm(ev, decision, persist_to_warm=persist_to_warm)
            self.last_decision = decision
            return decision

        self._proactive_last_fired_ms[cooldown_key] = now_ms
        chosen_effect = str(rule.get("effect") or eff_default)
        should_wake = bool(rule.get("should_wake", chosen_effect != eff_quiet))
        hot_ctx = self.recent_context(window_ms=attach_window_ms, exclude_seq=ev.seq if record else None)
        if should_wake:
            self.touch_conversation(actor, now_ms)
        decision = NuanceDecision(
            effect=chosen_effect,
            reason=str(rule.get("reason") or f"proactive_worker:{clean_kind}"),
            event=ev,
            addressed_actor=actor,
            conversation_active=should_wake or conv_active,
            conversation_remaining_ms=self.conversation_window_ms if should_wake else conv_rem_ms,
            hot_context=hot_ctx if should_wake else None,
            references_prior_context=False,
            should_wake=should_wake,
            metadata=_make_metadata(
                scorer_id="proactive_triggers",
                model_ref=model_ref,
                confidence=_coerce_float(rule.get("confidence")) or 1.0,
                latency_ms=(time.perf_counter() - t0) * 1000.0,
                provenance=f"proactive_trigger:worker_events:{clean_kind}",
                extra={"priority": rule.get("priority"), "worker_event": clean_kind},
            ),
        )
        self.last_decision = decision
        return decision

    # ------------------------------------------------------------------
    # Pluggable Scorer Chain Assembly & Interpretation
    # ------------------------------------------------------------------

    def _resolve_scorer_chain(self, data: dict[str, Any]) -> list[tuple[dict[str, Any], NuanceScorerFn, bool]]:
        """Assemble ordered enabled scorers from DATA `nuance_scorers.chain` + runtime registries."""
        ns = data.get("nuance_scorers") if isinstance(data.get("nuance_scorers"), dict) else {}
        raw_chain = ns.get("chain") if isinstance(ns.get("chain"), list) else []

        resolved: list[tuple[int, int, dict[str, Any], NuanceScorerFn, bool]] = []
        seen_ids: set[str] = set()

        for idx, entry in enumerate(raw_chain):
            if not isinstance(entry, dict):
                continue
            sid = str(entry.get("id") or entry.get("kind") or "").strip()
            kind = str(entry.get("kind") or sid).strip()
            if not sid:
                continue
            seen_ids.add(sid)

            # Check local or global runtime overrides for this id or kind
            override = (
                self._local_scorers.get(sid)
                or self._local_scorers.get(kind)
                or _GLOBAL_SCORERS.get(sid)
                or _GLOBAL_SCORERS.get(kind)
            )
            merged_spec = dict(entry)
            if override is not None and override.spec:
                merged_spec.update(override.spec)

            enabled = bool(merged_spec.get("enabled", True))
            if not enabled:
                continue

            fn = override.fn if override is not None else _SCORER_KINDS.get(kind)
            if fn is None:
                # Configured enabled scorer with missing implementation fails closed cleanly at runtime
                def _missing_scorer(_inp: ScorerInput, _sid: str = sid, _kind: str = kind) -> ScorerResult:
                    raise LookupError(f"no nuance scorer registered for id={_sid!r} kind={_kind!r}")

                fn = _missing_scorer

            order_val = (
                override.order
                if (override is not None and override.order is not None)
                else int(merged_spec.get("order", (idx + 1) * 10))
            )
            is_runtime_custom = override is not None and kind not in _SCORER_KINDS
            resolved.append((order_val, idx, merged_spec, fn, is_runtime_custom))

        # Append brand-new runtime scorers registered via register_nuance_scorer() not already in DATA chain
        runtime_merged: dict[str, _RegisteredScorer] = {}
        runtime_merged.update(_GLOBAL_SCORERS)
        runtime_merged.update(self._local_scorers)

        for r_idx, (name, reg) in enumerate(runtime_merged.items()):
            if name in seen_ids:
                continue
            if not reg.enabled:
                continue
            spec = dict(reg.spec)
            spec.setdefault("id", name)
            spec.setdefault("kind", name)
            spec.setdefault("model_ref", f"runtime:{name}")
            spec.setdefault("enabled", True)
            spec.setdefault("always_run", True)
            spec.setdefault("enforce_timeout", True)
            order_val = reg.order if reg.order is not None else int(spec.get("order", 100 + r_idx))
            resolved.append((order_val, len(raw_chain) + r_idx, spec, reg.fn, True))

        resolved.sort(key=lambda item: (item[0], item[1]))
        return [(spec, fn, is_custom) for _, _, spec, fn, is_custom in resolved]

    def _normalize_scorer_result(
        self,
        raw: Any,
        *,
        spec: dict[str, Any],
        ns: dict[str, Any],
        elapsed_ms: float,
    ) -> ScorerResult:
        sid = str(spec.get("id") or spec.get("kind") or "scorer")
        default_model_ref = str(spec.get("model_ref") or "")
        addressed_labels = {
            str(x).strip().lower() for x in (ns.get("addressed_class_labels") or ()) if str(x or "").strip()
        }
        monologue_labels = {
            str(x).strip().lower() for x in (ns.get("monologue_class_labels") or ()) if str(x or "").strip()
        }

        if isinstance(raw, ScorerResult):
            res = raw
            if not res.scorer_id:
                res.scorer_id = sid
            if not res.model_ref:
                res.model_ref = default_model_ref
            res.latency_ms = elapsed_ms
            return res

        if isinstance(raw, dict):
            probs, p_addr, p_mono = _extract_label_probs(
                raw,
                addressed_labels=addressed_labels,
                monologue_labels=monologue_labels,
            )
            conf = _coerce_float(raw.get("confidence"))
            sim = _coerce_float(raw.get("speaker_similarity"))
            if conf is None:
                if sim is not None:
                    conf = sim
                else:
                    cands = [v for v in (p_addr, p_mono) if v is not None]
                    if not cands and probs:
                        cands = list(probs.values())
                    conf = max(cands) if cands else None
            return ScorerResult(
                scorer_id=str(raw.get("scorer_id") or sid),
                model_ref=str(raw.get("model_ref") or default_model_ref),
                probs=probs,
                confidence=conf,
                verdict=str(raw["verdict"]).strip().lower() if raw.get("verdict") is not None else None,
                effect=str(raw["effect"]).strip() if raw.get("effect") is not None else None,
                reason=str(raw.get("reason") or ""),
                latency_ms=elapsed_ms,
                provenance=str(raw.get("provenance") or f"custom_scorer:{sid}"),
                speaker_similarity=sim,
                short_circuit=bool(raw.get("short_circuit", False)),
                extra={
                    k: v
                    for k, v in raw.items()
                    if k
                    not in (
                        "scorer_id",
                        "model_ref",
                        "probs",
                        "confidence",
                        "verdict",
                        "effect",
                        "reason",
                        "provenance",
                        "speaker_similarity",
                        "short_circuit",
                    )
                },
            )

        raise TypeError(f"nuance scorer {sid!r} returned unsupported type {type(raw).__name__}")

    def _interpret_scorer_result(
        self,
        res: ScorerResult,
        *,
        spec: dict[str, Any],
        ns: dict[str, Any],
        eff_unaddressed: str,
    ) -> tuple[str, str, float, str, str | None]:
        """Return `(action, reason, confidence, provenance, explicit_effect)` where action in {'wake','stay_quiet','pass'}."""
        fail_closed_eff = str(spec.get("fallback") or ns.get("fail_closed_effect") or eff_unaddressed)
        band = _parse_band(spec.get("abstain_band")) or _parse_band(ns.get("default_abstain_band"))
        mono_th = _coerce_float(spec.get("monologue_threshold"))
        if mono_th is None:
            mono_th = _coerce_float(ns.get("default_monologue_threshold"))
        wake_th = _coerce_float(spec.get("wake_threshold"))
        if wake_th is None:
            wake_th = _coerce_float(ns.get("default_wake_threshold"))

        addressed_labels = {
            str(x).strip().lower() for x in (ns.get("addressed_class_labels") or ()) if str(x or "").strip()
        }
        monologue_labels = {
            str(x).strip().lower() for x in (ns.get("monologue_class_labels") or ()) if str(x or "").strip()
        }
        p_addr_list = [v for k, v in res.probs.items() if k.lower() in addressed_labels]
        p_mono_list = [v for k, v in res.probs.items() if k.lower() in monologue_labels]
        p_addr = max(p_addr_list) if p_addr_list else None
        p_mono = max(p_mono_list) if p_mono_list else None

        verdict = (res.verdict or "").strip().lower()
        conf = res.confidence
        if conf is None:
            cands = [v for v in (p_addr, p_mono) if v is not None]
            conf = max(cands) if cands else 0.0

        # 1. Explicit pass (e.g. speaker verified / modality skipped)
        if verdict == "pass":
            return "pass", res.reason or "pass", conf, res.provenance or f"{res.scorer_id}:pass", None

        # 2. Explicit abstain -> fail-closed
        if verdict == "abstain":
            return (
                "stay_quiet",
                res.reason or "abstain_band",
                conf,
                res.provenance if res.provenance.startswith("fail_closed:") else "fail_closed:abstain_band",
                fail_closed_eff,
            )

        # 3. Explicit reject (e.g. speaker-ID mismatch) -> fail-closed / stay_quiet
        if verdict == "reject":
            return (
                "stay_quiet",
                res.reason or "scorer_rejected",
                conf,
                res.provenance or f"{res.scorer_id}:rejected",
                res.effect or str(spec.get("reject_effect") or fail_closed_eff),
            )

        # 4. Speaker similarity returned directly by a custom scorer
        if res.speaker_similarity is not None and p_addr is None and p_mono is None and not verdict:
            min_sim = _coerce_float(spec.get("min_similarity"))
            sim = res.speaker_similarity
            if min_sim is not None and sim >= min_sim:
                return "pass", res.reason or "speaker_verified", sim, res.provenance or f"{res.scorer_id}:verified", None
            if band is not None and band[0] <= sim < (min_sim if min_sim is not None else band[1]):
                return "stay_quiet", res.reason or "speaker_id_abstain", sim, "fail_closed:abstain_band", fail_closed_eff
            return (
                "stay_quiet",
                res.reason or "speaker_id_rejected",
                sim,
                res.provenance or f"{res.scorer_id}:rejected",
                res.effect or str(spec.get("reject_effect") or fail_closed_eff),
            )

        # 5. Probability-based decision using DATA thresholds & abstain band
        if p_mono is not None or p_addr is not None:
            if p_mono is not None and mono_th is not None and p_mono >= mono_th:
                return (
                    "stay_quiet",
                    res.reason or "monologue_or_camera",
                    p_mono,
                    res.provenance or f"{res.scorer_id}:monologue",
                    res.effect or fail_closed_eff,
                )
            if p_addr is not None and wake_th is not None and p_addr >= wake_th:
                return (
                    "wake",
                    res.reason or "scorer_addressed",
                    p_addr,
                    res.provenance or f"{res.scorer_id}:addressed",
                    res.effect,
                )
            if _in_band(p_addr, band) or _in_band(p_mono, band) or _in_band(conf, band):
                return (
                    "stay_quiet",
                    "abstain_band",
                    conf,
                    "fail_closed:abstain_band",
                    fail_closed_eff,
                )
            return (
                "stay_quiet",
                res.reason or "below_wake_threshold",
                conf,
                "fail_closed:low_confidence",
                fail_closed_eff,
            )

        # 6. Verdict-based decision (still guarded by DATA abstain_band and thresholds!)
        if verdict in ("stay_quiet", "quiet", "suppress", "monologue"):
            return (
                "stay_quiet",
                res.reason or "scorer_stay_quiet",
                conf,
                res.provenance or f"{res.scorer_id}:stay_quiet",
                res.effect or fail_closed_eff,
            )

        if verdict == "wake" or (res.effect and res.effect != fail_closed_eff):
            if wake_th is not None and conf < wake_th:
                if _in_band(conf, band):
                    return "stay_quiet", "abstain_band", conf, "fail_closed:abstain_band", fail_closed_eff
                return "stay_quiet", "below_wake_threshold", conf, "fail_closed:low_confidence", fail_closed_eff
            return (
                "wake",
                res.reason or f"scorer:{res.scorer_id}",
                conf,
                res.provenance or f"{res.scorer_id}:wake",
                res.effect,
            )

        # 7. Unrecognized/ambiguous scorer output -> fail closed!
        if _in_band(conf, band):
            return "stay_quiet", "abstain_band", conf, "fail_closed:abstain_band", fail_closed_eff
        return "stay_quiet", res.reason or "uncertain_scorer_output", conf, "fail_closed:uncertain", fail_closed_eff

    def _invoke_scorer_sync(
        self,
        fn: NuanceScorerFn,
        inp: ScorerInput,
        *,
        spec: dict[str, Any],
        timeout_ms: float,
        enforce_timeout: bool,
    ) -> tuple[Any, float, str | None]:
        """Run one scorer synchronously with strict timeout + crash containment."""
        t0 = time.perf_counter()
        kind = str(spec.get("kind") or "")
        timeout_s = max(0.001, timeout_ms / 1000.0)

        try:
            if inspect.iscoroutinefunction(fn):
                def _run_coro() -> Any:
                    return asyncio.run(asyncio.wait_for(fn(inp), timeout=timeout_s))

                fut = _SCORER_EXECUTOR.submit(_run_coro)
                raw = fut.result(timeout=timeout_s + 0.05)
            elif kind == "rules_fastpath" and not enforce_timeout:
                raw = fn(inp)
            elif enforce_timeout:
                fut = _SCORER_EXECUTOR.submit(fn, inp)
                raw = fut.result(timeout=timeout_s)
            else:
                raw = fn(inp)
        except (asyncio.TimeoutError, concurrent.futures.TimeoutError, TimeoutError):
            return None, (time.perf_counter() - t0) * 1000.0, "timeout"
        except Exception as exc:
            return exc, (time.perf_counter() - t0) * 1000.0, "error"

        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        if enforce_timeout and elapsed_ms > timeout_ms:
            return None, elapsed_ms, "timeout"
        return raw, elapsed_ms, None

    async def _invoke_scorer_async(
        self,
        fn: NuanceScorerFn,
        inp: ScorerInput,
        *,
        spec: dict[str, Any],
        timeout_ms: float,
        enforce_timeout: bool,
    ) -> tuple[Any, float, str | None]:
        """Run one scorer asynchronously with strict `asyncio.wait_for` timeout + crash containment."""
        t0 = time.perf_counter()
        kind = str(spec.get("kind") or "")
        timeout_s = max(0.001, timeout_ms / 1000.0)

        try:
            if inspect.iscoroutinefunction(fn):
                raw = await asyncio.wait_for(fn(inp), timeout=timeout_s)
            elif kind == "rules_fastpath" and not enforce_timeout:
                raw = fn(inp)
            elif enforce_timeout:
                raw = await asyncio.wait_for(asyncio.to_thread(fn, inp), timeout=timeout_s)
            else:
                raw = fn(inp)
        except (asyncio.TimeoutError, concurrent.futures.TimeoutError, TimeoutError):
            return None, (time.perf_counter() - t0) * 1000.0, "timeout"
        except Exception as exc:
            return exc, (time.perf_counter() - t0) * 1000.0, "error"

        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        if enforce_timeout and elapsed_ms > timeout_ms:
            return None, elapsed_ms, "timeout"
        return raw, elapsed_ms, None

    def _prepare_evaluation(
        self,
        text: str,
        *,
        modality: str,
        actor: str,
        source: str,
        surface: str | None,
        addressed_actor: str | None,
        known_actors: Sequence[str],
        quiet_by_default: bool | None,
        payload_ref: str | None,
        context_refs: Sequence[str],
        record: bool,
        attach_window_ms: int | None,
        obs_live: bool,
        camera_gaze: str | None,
        speaker_similarity: float | None,
        speaker_embedding: Sequence[float] | None,
        enrolled_embedding: Sequence[float] | None,
        features: dict[str, Any] | None,
        persist_to_warm: bool,
    ) -> tuple[dict[str, Any], NuanceDecision | None]:
        """Record event, check pre-chain rules (custom_rules/cancel/hand_out), and build chain context."""
        t0 = time.perf_counter()
        data = self._effective_data_config()
        ng = data.get("nuance_gate") if isinstance(data.get("nuance_gate"), dict) else {}
        ns = data.get("nuance_scorers") if isinstance(data.get("nuance_scorers"), dict) else {}
        effects = data.get("effects") if isinstance(data.get("effects"), dict) else {}

        eff_unaddressed = str(ns.get("fail_closed_effect") or effects.get("unaddressed") or "stay_quiet")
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
                    metadata=_make_metadata(
                        scorer_id="custom_rule",
                        model_ref="data:live-desk.json#custom_rules",
                        confidence=1.0,
                        latency_ms=(time.perf_counter() - t0) * 1000.0,
                        provenance=f"custom_rule:{r_effect}",
                    ),
                )
                if not should_wake:
                    self._persist_warm(ev, decision, persist_to_warm=persist_to_warm)
                self.last_decision = decision
                return {}, decision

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
                metadata=_make_metadata(
                    scorer_id="rules_fastpath",
                    model_ref="data:live-desk.json#nuance_gate.cancel_patterns",
                    confidence=1.0,
                    latency_ms=(time.perf_counter() - t0) * 1000.0,
                    provenance="rules_fastpath:cancel_phrase",
                ),
            )
            self.last_decision = decision
            return {}, decision

        # 3. Hand-out syntax dispatches to `hand_out_worker`.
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
                metadata=_make_metadata(
                    scorer_id="rules_fastpath",
                    model_ref="data:live-desk.json#nuance_gate.hand_out_patterns",
                    confidence=1.0,
                    latency_ms=(time.perf_counter() - t0) * 1000.0,
                    provenance="rules_fastpath:hand_out",
                ),
            )
            self.last_decision = decision
            return {}, decision

        always_active = {str(m).strip() for m in (ng.get("always_active_modalities") or ()) if str(m or "").strip()}
        explicit_sources = {
            str(s).strip().lower() for s in (ng.get("explicit_sources") or ()) if str(s or "").strip()
        }
        explicit_trigger = (
            clean_modality in always_active
            or clean_source in explicit_sources
            or addressed is not None
        )
        eff_quiet = (
            self.quiet_by_default_while_unaddressed if quiet_by_default is None else bool(quiet_by_default)
        )

        feat_bag = dict(features) if isinstance(features, dict) else {}
        eff_obs_live = bool(obs_live or feat_bag.get("obs_live", False))
        eff_camera_gaze = camera_gaze if camera_gaze is not None else feat_bag.get("camera_gaze")
        eff_sim = speaker_similarity if speaker_similarity is not None else _coerce_float(feat_bag.get("speaker_similarity"))
        eff_spk_emb = (
            tuple(float(x) for x in speaker_embedding)
            if speaker_embedding is not None
            else (
                tuple(float(x) for x in feat_bag["speaker_embedding"])
                if isinstance(feat_bag.get("speaker_embedding"), (list, tuple))
                else None
            )
        )
        eff_enr_emb = (
            tuple(float(x) for x in enrolled_embedding)
            if enrolled_embedding is not None
            else (
                tuple(float(x) for x in feat_bag["enrolled_embedding"])
                if isinstance(feat_bag.get("enrolled_embedding"), (list, tuple))
                else None
            )
        )

        prep = {
            "t0": t0,
            "data": data,
            "ng": ng,
            "ns": ns,
            "ev": ev,
            "now_ms": now_ms,
            "conv_active": conv_active,
            "conv_actor": conv_actor,
            "conv_rem_ms": conv_rem_ms,
            "addressed": addressed,
            "known_actors": tuple(str(x).strip() for x in (known_actors or ()) if str(x or "").strip()),
            "references_prior": references_prior,
            "clean_modality": clean_modality,
            "clean_source": clean_source,
            "clean_text": clean_text,
            "surface": surface,
            "explicit_trigger": explicit_trigger,
            "eff_quiet": eff_quiet,
            "eff_unaddressed": eff_unaddressed,
            "eff_addressed": eff_addressed,
            "eff_conversation": eff_conversation,
            "eff_steer": eff_steer,
            "eff_busy": eff_busy,
            "always_active": always_active,
            "explicit_sources": explicit_sources,
            "obs_live": eff_obs_live,
            "camera_gaze": str(eff_camera_gaze).strip() if eff_camera_gaze is not None else None,
            "speaker_similarity": eff_sim,
            "speaker_embedding": eff_spk_emb,
            "enrolled_embedding": eff_enr_emb,
            "features": feat_bag,
            "record": record,
            "attach_window_ms": attach_window_ms,
            "persist_to_warm": persist_to_warm,
        }
        return prep, None

    def _finalize_chain_decision(
        self,
        prep: dict[str, Any],
        *,
        action: str,
        deciding_scorer_id: str,
        deciding_model_ref: str,
        deciding_confidence: float,
        deciding_latency_ms: float,
        deciding_provenance: str,
        deciding_reason: str,
        deciding_effect: str | None,
        deciding_extra: dict[str, Any] | None,
        chain_trace: list[dict[str, Any]],
        worker_busy: bool,
        supports_steer: bool,
    ) -> NuanceDecision:
        ev: LiveDeskEvent = prep["ev"]
        now_ms: int = prep["now_ms"]
        conv_active: bool = prep["conv_active"]
        conv_actor: str | None = prep["conv_actor"]
        conv_rem_ms: int = prep["conv_rem_ms"]
        addressed: str | None = prep["addressed"]
        references_prior: bool = prep["references_prior"]
        eff_unaddressed: str = prep["eff_unaddressed"]
        eff_addressed: str = prep["eff_addressed"]
        eff_conversation: str = prep["eff_conversation"]
        eff_steer: str = prep["eff_steer"]
        eff_busy: str = prep["eff_busy"]
        record: bool = prep["record"]
        attach_window_ms: int | None = prep["attach_window_ms"]
        persist_to_warm: bool = prep["persist_to_warm"]

        extra = dict(deciding_extra or {})
        extra["chain"] = chain_trace
        meta = _make_metadata(
            scorer_id=deciding_scorer_id,
            model_ref=deciding_model_ref,
            confidence=deciding_confidence,
            latency_ms=deciding_latency_ms,
            provenance=deciding_provenance,
            extra=extra,
        )

        if action != "wake":
            final_effect = deciding_effect or eff_unaddressed
            decision = NuanceDecision(
                effect=final_effect,
                reason=deciding_reason or "stay_quiet",
                event=ev,
                addressed_actor=None,
                conversation_active=conv_active,
                conversation_remaining_ms=conv_rem_ms,
                hot_context=None,
                references_prior_context=references_prior,
                should_wake=False,
                metadata=meta,
            )
            self._persist_warm(ev, decision, persist_to_warm=persist_to_warm)
            self.last_decision = decision
            return decision

        target_actor = addressed or conv_actor
        self.touch_conversation(target_actor, now_ms)
        hot_ctx = self.recent_context(window_ms=attach_window_ms, exclude_seq=ev.seq if record else None)

        if deciding_effect and deciding_effect != eff_addressed:
            chosen_effect = deciding_effect
            reason = deciding_reason or f"scorer:{deciding_scorer_id}"
        elif worker_busy and supports_steer:
            chosen_effect = eff_steer
            reason = "busy_worker_steer"
        elif worker_busy:
            chosen_effect = eff_busy
            reason = "busy_worker_coalesce"
        elif addressed is not None:
            chosen_effect = eff_addressed
            reason = deciding_reason or "addressed_by_name"
        elif prep["clean_modality"] in prep["always_active"]:
            chosen_effect = eff_addressed
            reason = deciding_reason or f"explicit_modality:{prep['clean_modality']}"
        elif prep["clean_source"] in prep["explicit_sources"]:
            chosen_effect = eff_addressed
            reason = deciding_reason or f"explicit_source:{prep['clean_source']}"
        elif conv_active:
            chosen_effect = eff_conversation
            reason = deciding_reason or "conversation_window"
        else:
            chosen_effect = eff_addressed
            reason = deciding_reason or "open_listening"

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
            metadata=meta,
        )
        self.last_decision = decision
        return decision

    def _build_scorer_input(self, prep: dict[str, Any], spec: dict[str, Any]) -> ScorerInput:
        return ScorerInput(
            text=prep["clean_text"],
            modality=prep["clean_modality"],
            actor=prep["ev"].actor,
            source=prep["clean_source"],
            surface=prep["surface"],
            addressed_actor=prep["addressed"],
            known_actors=prep["known_actors"],
            conversation_active=prep["conv_active"],
            conversation_actor=prep["conv_actor"],
            conversation_remaining_ms=prep["conv_rem_ms"],
            quiet_by_default=prep["eff_quiet"],
            explicit_trigger=prep["explicit_trigger"],
            references_prior_context=prep["references_prior"],
            obs_live=prep["obs_live"],
            camera_gaze=prep["camera_gaze"],
            speaker_similarity=prep["speaker_similarity"],
            speaker_embedding=prep["speaker_embedding"],
            enrolled_embedding=prep["enrolled_embedding"],
            recent_events_count=len(self.ring),
            event=prep["ev"],
            features=prep["features"],
            scorer_config=spec,
            desk_config=prep["data"],
            ring=self.ring,
        )

    def _should_skip_scorer(
        self,
        *,
        current_action: str | None,
        short_circuited: bool,
        spec: dict[str, Any],
        is_custom: bool,
    ) -> bool:
        if current_action is None:
            return False
        if bool(spec.get("always_run", False)) or is_custom:
            return False
        if short_circuited:
            return True
        if current_action == "stay_quiet" and not bool(spec.get("can_promote_unaddressed", False)):
            return True
        return False

    def evaluate(
        self,
        text: str,
        *,
        modality: str = "voice",
        actor: str = "person",
        source: str = "live",
        surface: str | None = None,
        addressed_actor: str | None = None,
        known_actors: Sequence[str] = (),
        worker_busy: bool = False,
        supports_steer: bool = False,
        quiet_by_default: bool | None = None,
        payload_ref: str | None = None,
        context_refs: Sequence[str] = (),
        record: bool = True,
        attach_window_ms: int | None = None,
        obs_live: bool = False,
        camera_gaze: str | None = None,
        speaker_similarity: float | None = None,
        speaker_embedding: Sequence[float] | None = None,
        enrolled_embedding: Sequence[float] | None = None,
        features: dict[str, Any] | None = None,
        persist_to_warm: bool = True,
    ) -> NuanceDecision:
        """Classify an incoming multimodal event locally via the pluggable fail-closed DATA scorer chain."""
        if str(modality or "").strip() == "worker_event" and isinstance(features, dict) and features.get("worker_event"):
            return self.evaluate_proactive_trigger(
                str(features["worker_event"]),
                text,
                actor=actor,
                obs_live=obs_live,
                camera_gaze=camera_gaze,
                payload_ref=payload_ref,
                context_refs=context_refs,
                record=record,
                attach_window_ms=attach_window_ms,
                persist_to_warm=persist_to_warm,
            )

        prep, early = self._prepare_evaluation(
            text,
            modality=modality,
            actor=actor,
            source=source,
            surface=surface,
            addressed_actor=addressed_actor,
            known_actors=known_actors,
            quiet_by_default=quiet_by_default,
            payload_ref=payload_ref,
            context_refs=context_refs,
            record=record,
            attach_window_ms=attach_window_ms,
            obs_live=obs_live,
            camera_gaze=camera_gaze,
            speaker_similarity=speaker_similarity,
            speaker_embedding=speaker_embedding,
            enrolled_embedding=enrolled_embedding,
            features=features,
            persist_to_warm=persist_to_warm,
        )
        if early is not None:
            return early

        data = prep["data"]
        ns = prep["ns"]
        eff_unaddressed = prep["eff_unaddressed"]
        chain = self._resolve_scorer_chain(data)
        default_timeout = _coerce_float(ns.get("default_timeout_ms")) or 150.0

        current_action: str | None = None
        deciding_sid = "fail_closed_empty_chain"
        deciding_model_ref = ""
        deciding_conf = 0.0
        deciding_latency = 0.0
        deciding_prov = "fail_closed:no_enabled_scorers"
        deciding_reason = "no_enabled_scorers"
        deciding_effect: str | None = eff_unaddressed
        deciding_extra: dict[str, Any] = {}
        propagated_taint_extra: dict[str, Any] = {}
        short_circuited = False
        chain_trace: list[dict[str, Any]] = []

        for spec, fn, is_custom in chain:
            if self._should_skip_scorer(
                current_action=current_action,
                short_circuited=short_circuited,
                spec=spec,
                is_custom=is_custom,
            ):
                continue

            sid = str(spec.get("id") or spec.get("kind") or "scorer")
            model_ref = str(spec.get("model_ref") or "")
            timeout_ms = _coerce_float(spec.get("timeout_ms"))
            if timeout_ms is None:
                timeout_ms = default_timeout
            enforce_timeout = bool(spec.get("enforce_timeout", str(spec.get("kind") or "") != "rules_fastpath"))

            inp = self._build_scorer_input(prep, spec)
            raw, elapsed_ms, err_kind = self._invoke_scorer_sync(
                fn,
                inp,
                spec=spec,
                timeout_ms=timeout_ms,
                enforce_timeout=enforce_timeout,
            )

            if err_kind is not None:
                fail_eff = str(spec.get("fallback") or eff_unaddressed)
                prov = f"fail_closed:{err_kind}"
                reason = f"scorer_{err_kind}"
                extra_info: dict[str, Any] = {"timeout_ms": timeout_ms} if err_kind == "timeout" else {"error": f"{type(raw).__name__}: {raw}"}
                chain_trace.append(
                    _make_metadata(
                        scorer_id=sid,
                        model_ref=model_ref,
                        confidence=0.0,
                        latency_ms=elapsed_ms,
                        provenance=prov,
                        extra={"action": "stay_quiet", "reason": reason, **extra_info},
                    )
                )
                return self._finalize_chain_decision(
                    prep,
                    action="stay_quiet",
                    deciding_scorer_id=sid,
                    deciding_model_ref=model_ref,
                    deciding_confidence=0.0,
                    deciding_latency_ms=elapsed_ms,
                    deciding_provenance=prov,
                    deciding_reason=reason,
                    deciding_effect=fail_eff,
                    deciding_extra=extra_info,
                    chain_trace=chain_trace,
                    worker_busy=worker_busy,
                    supports_steer=supports_steer,
                )

            try:
                res = self._normalize_scorer_result(raw, spec=spec, ns=ns, elapsed_ms=elapsed_ms)
            except Exception as exc:
                fail_eff = str(spec.get("fallback") or eff_unaddressed)
                extra_info = {"error": f"{type(exc).__name__}: {exc}"}
                chain_trace.append(
                    _make_metadata(
                        scorer_id=sid,
                        model_ref=model_ref,
                        confidence=0.0,
                        latency_ms=elapsed_ms,
                        provenance="fail_closed:error",
                        extra={"action": "stay_quiet", "reason": "scorer_error", **extra_info},
                    )
                )
                return self._finalize_chain_decision(
                    prep,
                    action="stay_quiet",
                    deciding_scorer_id=sid,
                    deciding_model_ref=model_ref,
                    deciding_confidence=0.0,
                    deciding_latency_ms=elapsed_ms,
                    deciding_provenance="fail_closed:error",
                    deciding_reason="scorer_error",
                    deciding_effect=fail_eff,
                    deciding_extra=extra_info,
                    chain_trace=chain_trace,
                    worker_busy=worker_busy,
                    supports_steer=supports_steer,
                )

            act, reason, conf, prov, exp_eff = self._interpret_scorer_result(
                res,
                spec=spec,
                ns=ns,
                eff_unaddressed=eff_unaddressed,
            )
            step_extra: dict[str, Any] = {"action": act, "reason": reason}
            if res.probs:
                step_extra["probs"] = dict(res.probs)
            if res.speaker_similarity is not None:
                step_extra["speaker_similarity"] = res.speaker_similarity
            for _tk in _TAINT_PROPAGATION_KEYS:
                if _tk in res.extra:
                    step_extra[_tk] = res.extra[_tk]
                    propagated_taint_extra[_tk] = res.extra[_tk]
            chain_trace.append(
                _make_metadata(
                    scorer_id=res.scorer_id,
                    model_ref=res.model_ref,
                    confidence=conf,
                    latency_ms=res.latency_ms,
                    provenance=prov,
                    extra=step_extra,
                )
            )

            if act == "pass":
                continue

            current_action = act
            deciding_sid = res.scorer_id
            deciding_model_ref = res.model_ref
            deciding_conf = conf
            deciding_latency = res.latency_ms
            deciding_prov = prov
            deciding_reason = reason
            deciding_effect = exp_eff
            deciding_extra = dict(res.extra)
            if res.probs:
                deciding_extra["probs"] = dict(res.probs)
            if res.speaker_similarity is not None:
                deciding_extra["speaker_similarity"] = res.speaker_similarity

            if act == "stay_quiet":
                if res.short_circuit or prov.startswith("fail_closed:") or reason.startswith("speaker_id_"):
                    short_circuited = True

        merged_extra = dict(propagated_taint_extra)
        merged_extra.update(deciding_extra)
        return self._finalize_chain_decision(
            prep,
            action=current_action or "stay_quiet",
            deciding_scorer_id=deciding_sid,
            deciding_model_ref=deciding_model_ref,
            deciding_confidence=deciding_conf,
            deciding_latency_ms=deciding_latency,
            deciding_provenance=deciding_prov,
            deciding_reason=deciding_reason,
            deciding_effect=deciding_effect,
            deciding_extra=merged_extra,
            chain_trace=chain_trace,
            worker_busy=worker_busy,
            supports_steer=supports_steer,
        )

    async def evaluate_async(
        self,
        text: str,
        *,
        modality: str = "voice",
        actor: str = "person",
        source: str = "live",
        surface: str | None = None,
        addressed_actor: str | None = None,
        known_actors: Sequence[str] = (),
        worker_busy: bool = False,
        supports_steer: bool = False,
        quiet_by_default: bool | None = None,
        payload_ref: str | None = None,
        context_refs: Sequence[str] = (),
        record: bool = True,
        attach_window_ms: int | None = None,
        obs_live: bool = False,
        camera_gaze: str | None = None,
        speaker_similarity: float | None = None,
        speaker_embedding: Sequence[float] | None = None,
        enrolled_embedding: Sequence[float] | None = None,
        features: dict[str, Any] | None = None,
        persist_to_warm: bool = True,
    ) -> NuanceDecision:
        """Async version of `evaluate()` supporting async & HTTP/ONNX scorers with strict `asyncio.wait_for` timeouts."""
        if str(modality or "").strip() == "worker_event" and isinstance(features, dict) and features.get("worker_event"):
            return self.evaluate_proactive_trigger(
                str(features["worker_event"]),
                text,
                actor=actor,
                obs_live=obs_live,
                camera_gaze=camera_gaze,
                payload_ref=payload_ref,
                context_refs=context_refs,
                record=record,
                attach_window_ms=attach_window_ms,
                persist_to_warm=persist_to_warm,
            )

        prep, early = self._prepare_evaluation(
            text,
            modality=modality,
            actor=actor,
            source=source,
            surface=surface,
            addressed_actor=addressed_actor,
            known_actors=known_actors,
            quiet_by_default=quiet_by_default,
            payload_ref=payload_ref,
            context_refs=context_refs,
            record=record,
            attach_window_ms=attach_window_ms,
            obs_live=obs_live,
            camera_gaze=camera_gaze,
            speaker_similarity=speaker_similarity,
            speaker_embedding=speaker_embedding,
            enrolled_embedding=enrolled_embedding,
            features=features,
            persist_to_warm=persist_to_warm,
        )
        if early is not None:
            return early

        data = prep["data"]
        ns = prep["ns"]
        eff_unaddressed = prep["eff_unaddressed"]
        chain = self._resolve_scorer_chain(data)
        default_timeout = _coerce_float(ns.get("default_timeout_ms")) or 150.0

        current_action: str | None = None
        deciding_sid = "fail_closed_empty_chain"
        deciding_model_ref = ""
        deciding_conf = 0.0
        deciding_latency = 0.0
        deciding_prov = "fail_closed:no_enabled_scorers"
        deciding_reason = "no_enabled_scorers"
        deciding_effect: str | None = eff_unaddressed
        deciding_extra: dict[str, Any] = {}
        propagated_taint_extra: dict[str, Any] = {}
        short_circuited = False
        chain_trace: list[dict[str, Any]] = []

        for spec, fn, is_custom in chain:
            if self._should_skip_scorer(
                current_action=current_action,
                short_circuited=short_circuited,
                spec=spec,
                is_custom=is_custom,
            ):
                continue

            sid = str(spec.get("id") or spec.get("kind") or "scorer")
            model_ref = str(spec.get("model_ref") or "")
            timeout_ms = _coerce_float(spec.get("timeout_ms"))
            if timeout_ms is None:
                timeout_ms = default_timeout
            enforce_timeout = bool(spec.get("enforce_timeout", str(spec.get("kind") or "") != "rules_fastpath"))

            inp = self._build_scorer_input(prep, spec)
            raw, elapsed_ms, err_kind = await self._invoke_scorer_async(
                fn,
                inp,
                spec=spec,
                timeout_ms=timeout_ms,
                enforce_timeout=enforce_timeout,
            )

            if err_kind is not None:
                fail_eff = str(spec.get("fallback") or eff_unaddressed)
                prov = f"fail_closed:{err_kind}"
                reason = f"scorer_{err_kind}"
                extra_info: dict[str, Any] = {"timeout_ms": timeout_ms} if err_kind == "timeout" else {"error": f"{type(raw).__name__}: {raw}"}
                chain_trace.append(
                    _make_metadata(
                        scorer_id=sid,
                        model_ref=model_ref,
                        confidence=0.0,
                        latency_ms=elapsed_ms,
                        provenance=prov,
                        extra={"action": "stay_quiet", "reason": reason, **extra_info},
                    )
                )
                return self._finalize_chain_decision(
                    prep,
                    action="stay_quiet",
                    deciding_scorer_id=sid,
                    deciding_model_ref=model_ref,
                    deciding_confidence=0.0,
                    deciding_latency_ms=elapsed_ms,
                    deciding_provenance=prov,
                    deciding_reason=reason,
                    deciding_effect=fail_eff,
                    deciding_extra=extra_info,
                    chain_trace=chain_trace,
                    worker_busy=worker_busy,
                    supports_steer=supports_steer,
                )

            try:
                res = self._normalize_scorer_result(raw, spec=spec, ns=ns, elapsed_ms=elapsed_ms)
            except Exception as exc:
                fail_eff = str(spec.get("fallback") or eff_unaddressed)
                extra_info = {"error": f"{type(exc).__name__}: {exc}"}
                chain_trace.append(
                    _make_metadata(
                        scorer_id=sid,
                        model_ref=model_ref,
                        confidence=0.0,
                        latency_ms=elapsed_ms,
                        provenance="fail_closed:error",
                        extra={"action": "stay_quiet", "reason": "scorer_error", **extra_info},
                    )
                )
                return self._finalize_chain_decision(
                    prep,
                    action="stay_quiet",
                    deciding_scorer_id=sid,
                    deciding_model_ref=model_ref,
                    deciding_confidence=0.0,
                    deciding_latency_ms=elapsed_ms,
                    deciding_provenance="fail_closed:error",
                    deciding_reason="scorer_error",
                    deciding_effect=fail_eff,
                    deciding_extra=extra_info,
                    chain_trace=chain_trace,
                    worker_busy=worker_busy,
                    supports_steer=supports_steer,
                )

            act, reason, conf, prov, exp_eff = self._interpret_scorer_result(
                res,
                spec=spec,
                ns=ns,
                eff_unaddressed=eff_unaddressed,
            )
            step_extra: dict[str, Any] = {"action": act, "reason": reason}
            if res.probs:
                step_extra["probs"] = dict(res.probs)
            if res.speaker_similarity is not None:
                step_extra["speaker_similarity"] = res.speaker_similarity
            for _tk in _TAINT_PROPAGATION_KEYS:
                if _tk in res.extra:
                    step_extra[_tk] = res.extra[_tk]
                    propagated_taint_extra[_tk] = res.extra[_tk]
            chain_trace.append(
                _make_metadata(
                    scorer_id=res.scorer_id,
                    model_ref=res.model_ref,
                    confidence=conf,
                    latency_ms=res.latency_ms,
                    provenance=prov,
                    extra=step_extra,
                )
            )

            if act == "pass":
                continue

            current_action = act
            deciding_sid = res.scorer_id
            deciding_model_ref = res.model_ref
            deciding_conf = conf
            deciding_latency = res.latency_ms
            deciding_prov = prov
            deciding_reason = reason
            deciding_effect = exp_eff
            deciding_extra = dict(res.extra)
            if res.probs:
                deciding_extra["probs"] = dict(res.probs)
            if res.speaker_similarity is not None:
                deciding_extra["speaker_similarity"] = res.speaker_similarity

            if act == "stay_quiet":
                if res.short_circuit or prov.startswith("fail_closed:") or reason.startswith("speaker_id_"):
                    short_circuited = True

        merged_extra = dict(propagated_taint_extra)
        merged_extra.update(deciding_extra)
        return self._finalize_chain_decision(
            prep,
            action=current_action or "stay_quiet",
            deciding_scorer_id=deciding_sid,
            deciding_model_ref=deciding_model_ref,
            deciding_confidence=deciding_conf,
            deciding_latency_ms=deciding_latency,
            deciding_provenance=deciding_prov,
            deciding_reason=deciding_reason,
            deciding_effect=deciding_effect,
            deciding_extra=merged_extra,
            chain_trace=chain_trace,
            worker_busy=worker_busy,
            supports_steer=supports_steer,
        )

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
        """Evaluate synchronously and immediately dispatch through the open effect registry."""
        decision = self.evaluate(text, **evaluate_kwargs)
        result = self.dispatch(decision, context=context)
        return decision, result

    async def handle_event_async(
        self,
        text: str,
        *,
        context: dict[str, Any] | None = None,
        **evaluate_kwargs: Any,
    ) -> tuple[NuanceDecision, Any]:
        """Evaluate asynchronously and immediately dispatch through the open effect registry."""
        decision = await self.evaluate_async(text, **evaluate_kwargs)
        result = self.dispatch(decision, context=context)
        return decision, result

    def status(self) -> dict[str, Any]:
        active, conv_actor, rem_ms = self.conversation_active()
        enabled_chain = [spec.get("id") for spec, _, _ in self._resolve_scorer_chain(self._effective_data_config())]
        return {
            "quiet_by_default_while_unaddressed": self.quiet_by_default_while_unaddressed,
            "conversation_window_ms": self.conversation_window_ms,
            "conversation_active": active,
            "conversation_actor": conv_actor,
            "conversation_remaining_ms": rem_ms,
            "ring": self.ring.stats(),
            "registered_effects": sorted(set(_EFFECT_HANDLERS) | set(self._local_handlers)),
            "registered_scorers": list(self.list_nuance_scorers()),
            "enabled_scorers": enabled_chain,
            "effect_counts": dict(self.effect_counts),
            "last_effect": self.last_decision.effect if self.last_decision is not None else None,
        }
