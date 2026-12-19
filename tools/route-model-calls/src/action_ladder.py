"""DATA-driven Action Execution Ladder (V68 Gray Newfield rule).

Resolves structured execution interfaces (CLI, MCP/Trillion tools, native app APIs /
AppleScript / IPC, OS Accessibility elements) BEFORE pixel-vision screen clicking.

Zero closed enums: rung definitions, domain matchers, app overrides, and planner
guidance are read from `read-data/action-execution-ladder.json` (or any caller-supplied
DATA file/dict). Any app or domain can declare custom rung kinds and ordering in DATA
without modifying code.
"""

from __future__ import annotations

import inspect
import json
import re
import time
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterable, Mapping

_DEFAULT_LADDER_PATH = Path(__file__).resolve().parents[1] / "read-data" / "action-execution-ladder.json"
_LADDER_PATH: Path = _DEFAULT_LADDER_PATH
_CFG_CACHE: tuple[Path, float, dict[str, Any]] | None = None
_PATTERN_CACHE: dict[str, re.Pattern[str]] = {}


@dataclass(frozen=True)
class RungCandidate:
    """One candidate execution rung on the resolved action ladder."""

    rung_id: str
    label: str
    rank: int
    source: str
    structured: bool
    is_screen_fallback: bool
    available: bool
    unavailable_reason: str | None = None
    interface_detail: str | None = None
    command_hint: str | None = None
    typical_latency_ms: float | None = None
    metadata: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass(frozen=True)
class LadderResolution:
    """Deterministic result of resolving the Action Execution Ladder for a task."""

    task: str
    domain: str
    app: str | None
    matched_patterns: tuple[str, ...]
    selected: RungCandidate
    ordered_rungs: tuple[RungCandidate, ...]
    used_fallback_to_screen: bool
    fallback_reasons: tuple[dict[str, str], ...]
    rationale: str
    resolve_ms: float

    @property
    def selected_rung_id(self) -> str:
        return self.selected.rung_id

    @property
    def structured_first(self) -> bool:
        return self.selected.structured and not self.used_fallback_to_screen

    def to_dict(self) -> dict[str, Any]:
        return {
            "task": self.task,
            "domain": self.domain,
            "app": self.app,
            "matched_patterns": list(self.matched_patterns),
            "selected": self.selected.to_dict(),
            "selected_rung_id": self.selected_rung_id,
            "structured_first": self.structured_first,
            "ordered_rungs": [r.to_dict() for r in self.ordered_rungs],
            "used_fallback_to_screen": self.used_fallback_to_screen,
            "fallback_reasons": list(self.fallback_reasons),
            "rationale": self.rationale,
            "resolve_ms": self.resolve_ms,
        }


@dataclass(frozen=True)
class ExecutionAttempt:
    """Recorded attempt for one rung during ladder-ordered dispatch."""

    rung_id: str
    structured: bool
    is_screen_fallback: bool
    ok: bool
    duration_ms: float
    output: Any = None
    error: str | None = None

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass(frozen=True)
class ExecutionOutcome:
    """End-to-end result of executing a task down the Action Execution Ladder."""

    resolution: LadderResolution
    executed_rung_id: str | None
    used_fallback_to_screen: bool
    ok: bool
    output: Any
    attempts: tuple[ExecutionAttempt, ...]
    total_ms: float

    def to_dict(self) -> dict[str, Any]:
        return {
            "resolution": self.resolution.to_dict(),
            "executed_rung_id": self.executed_rung_id,
            "used_fallback_to_screen": self.used_fallback_to_screen,
            "ok": self.ok,
            "output": self.output,
            "attempts": [a.to_dict() for a in self.attempts],
            "total_ms": self.total_ms,
        }


def configure_ladder_file(path: str | Path) -> dict[str, Any]:
    """Point the default ladder loader at a custom DATA JSON file and reload it."""
    global _LADDER_PATH, _CFG_CACHE
    _LADDER_PATH = Path(path)
    _CFG_CACHE = None
    return load_ladder_config()


def load_ladder_config(path: str | Path | None = None) -> dict[str, Any]:
    """Load `action-execution-ladder.json` (cached by path + mtime so DATA edits apply live)."""
    global _CFG_CACHE
    target = Path(path) if path is not None else _LADDER_PATH
    stat_mtime = target.stat().st_mtime
    if path is None and _CFG_CACHE is not None and _CFG_CACHE[0] == target and _CFG_CACHE[1] == stat_mtime:
        return _CFG_CACHE[2]
    parsed = json.loads(target.read_text(encoding="utf-8"))
    if not isinstance(parsed, dict):
        raise ValueError(f"action execution ladder DATA at {target} must be a JSON object")
    if path is None:
        _CFG_CACHE = (target, stat_mtime, parsed)
    return parsed


def _compile_pattern(pattern: str) -> re.Pattern[str]:
    cached = _PATTERN_CACHE.get(pattern)
    if cached is None:
        cached = re.compile(pattern, re.IGNORECASE)
        _PATTERN_CACHE[pattern] = cached
    return cached


def _lookup_app_row(app: str | None, cfg: Mapping[str, Any]) -> tuple[str | None, dict[str, Any] | None]:
    if not app:
        return None, None
    needle = app.strip().casefold()
    if not needle:
        return None, None
    apps = cfg.get("apps")
    if not isinstance(apps, Mapping):
        return None, None
    for key, row in apps.items():
        if not isinstance(row, Mapping):
            continue
        if str(key).casefold() == needle:
            return str(key), dict(row)
        aliases = row.get("aliases") or ()
        if any(str(alias).casefold() == needle for alias in aliases):
            return str(key), dict(row)
    return None, None


def infer_domain(
    task: str,
    *,
    app: str | None = None,
    config: Mapping[str, Any] | None = None,
) -> tuple[str, list[str]]:
    """Infer the DATA domain id for `task` (and optional `app`), returning `(domain_id, matched_patterns)`."""
    cfg = config if isinstance(config, Mapping) else load_ladder_config()
    domains = cfg.get("domains") if isinstance(cfg.get("domains"), Mapping) else {}
    text = str(task or "").strip()

    best_domain: str | None = None
    best_hits: list[str] = []
    if text:
        for dom_id, dom_row in domains.items():
            if not isinstance(dom_row, Mapping):
                continue
            hits: list[str] = []
            for pat in dom_row.get("patterns") or ():
                if not isinstance(pat, str) or not pat.strip():
                    continue
                if _compile_pattern(pat).search(text):
                    hits.append(pat)
            if len(hits) > len(best_hits):
                best_domain = str(dom_id)
                best_hits = hits

    if best_domain is not None:
        return best_domain, best_hits

    _, app_row = _lookup_app_row(app, cfg)
    if app_row and isinstance(app_row.get("domain"), str) and app_row["domain"].strip():
        return app_row["domain"].strip(), []

    if "general" in domains:
        return "general", []
    if domains:
        return str(next(iter(domains.keys()))), []
    return "general", []


def _normalize_availability(
    available_interfaces: Mapping[str, bool] | Iterable[str] | None,
) -> tuple[dict[str, bool] | None, set[str] | None]:
    """Return `(explicit_bool_map, allowed_set)`.

    - `None` means all declared rungs are assumed available unless marked failed.
    - A `Mapping[str, bool]` specifies exact availability per rung id; unspecified
      rungs default to True unless `screen_pixel` is also explicitly disabled.
    - Any other `Iterable[str]` (set/list/tuple) is an explicit allow-list of
      currently available rung ids.
    """
    if available_interfaces is None:
        return None, None
    if isinstance(available_interfaces, Mapping):
        return {str(k): bool(v) for k, v in available_interfaces.items()}, None
    return None, {str(item) for item in available_interfaces}


def resolve_ladder(
    task: str,
    *,
    domain: str | None = None,
    app: str | None = None,
    available_interfaces: Mapping[str, bool] | Iterable[str] | None = None,
    failed_rungs: Iterable[str] | None = None,
    extra_rungs: Iterable[Mapping[str, Any]] | None = None,
    config: Mapping[str, Any] | None = None,
) -> LadderResolution:
    """Resolve the ordered execution ladder for `task` from DATA.

    Always picks the highest-ranked available structured interface FIRST, falling back
    to a screen/pixel rung ONLY when no structured interface applies, is available, or
    all structured rungs have failed.
    """
    t0 = time.perf_counter()
    cfg = config if isinstance(config, Mapping) else load_ladder_config()
    policy = cfg.get("policy") if isinstance(cfg.get("policy"), Mapping) else {}
    screen_rung_id = str(policy.get("screen_rung_id") or "screen_pixel")
    structured_first = bool(policy.get("structured_first", True))

    rungs_table: dict[str, dict[str, Any]] = {}
    raw_rungs = cfg.get("rungs") if isinstance(cfg.get("rungs"), Mapping) else {}
    for k, v in raw_rungs.items():
        if isinstance(v, Mapping):
            rungs_table[str(k)] = dict(v)

    app_key, app_row = _lookup_app_row(app, cfg)
    matched_patterns: list[str] = []
    if domain and str(domain).strip():
        resolved_domain = str(domain).strip()
    else:
        resolved_domain, matched_patterns = infer_domain(task, app=app, config=cfg)

    domains = cfg.get("domains") if isinstance(cfg.get("domains"), Mapping) else {}
    domain_row = domains.get(resolved_domain) if isinstance(domains.get(resolved_domain), Mapping) else {}

    # Determine base ordering: app override > domain ladder > default_ladder > rungs_table keys
    source_tag = "default"
    raw_order: list[str] = []
    if app_row and isinstance(app_row.get("ladder"), list) and app_row["ladder"]:
        raw_order = [str(r) for r in app_row["ladder"] if str(r).strip()]
        source_tag = f"app:{app_key}"
    elif isinstance(domain_row.get("ladder"), list) and domain_row["ladder"]:
        raw_order = [str(r) for r in domain_row["ladder"] if str(r).strip()]
        source_tag = f"domain:{resolved_domain}"
    elif isinstance(cfg.get("default_ladder"), list) and cfg["default_ladder"]:
        raw_order = [str(r) for r in cfg["default_ladder"] if str(r).strip()]
        source_tag = "default"
    else:
        raw_order = list(rungs_table.keys())

    # Inject caller-supplied DATA rungs with zero closed enums.
    extra_meta: dict[str, dict[str, Any]] = {}
    for idx, extra in enumerate(extra_rungs or ()):
        if not isinstance(extra, Mapping):
            continue
        rid = str(extra.get("rung_id") or extra.get("id") or "").strip()
        if not rid:
            continue
        merged = dict(rungs_table.get(rid, {}))
        merged.update(extra)
        rungs_table[rid] = merged
        extra_meta[rid] = merged
        if rid not in raw_order:
            insert_at = extra.get("insert_at")
            if isinstance(insert_at, int) and 0 <= insert_at <= len(raw_order):
                raw_order.insert(insert_at, rid)
            elif merged.get("is_screen_fallback"):
                raw_order.append(rid)
            else:
                # Insert custom structured rungs before the screen fallback rung.
                fallback_pos = next(
                    (
                        i
                        for i, existing in enumerate(raw_order)
                        if rungs_table.get(existing, {}).get("is_screen_fallback") or existing == screen_rung_id
                    ),
                    len(raw_order),
                )
                raw_order.insert(fallback_pos, rid)

    # Guarantee screen fallback exists at the tail if declared in rungs_table.
    if screen_rung_id not in raw_order and screen_rung_id in rungs_table:
        raw_order.append(screen_rung_id)

    # Deduplicate while preserving order.
    dedup_order: list[str] = []
    seen: set[str] = set()
    for rid in raw_order:
        if rid not in seen:
            seen.add(rid)
            dedup_order.append(rid)

    explicit_map, allow_set = _normalize_availability(available_interfaces)
    failed_set = {str(r) for r in (failed_rungs or ())}
    app_interfaces = app_row.get("interfaces") if (app_row and isinstance(app_row.get("interfaces"), Mapping)) else {}

    candidates: list[RungCandidate] = []
    for pos, rid in enumerate(dedup_order):
        meta = rungs_table.get(rid, {})
        is_fallback = bool(meta.get("is_screen_fallback", rid == screen_rung_id))
        is_structured = bool(meta.get("structured", not is_fallback))
        rung_source = "extra_data" if rid in extra_meta else source_tag

        available = True
        reason: str | None = None
        if rid in failed_set:
            available = False
            reason = "structured_call_failed" if is_structured else "rung_failed"
        elif explicit_map is not None and rid in explicit_map:
            available = explicit_map[rid]
            if not available:
                reason = "interface_unavailable"
        elif allow_set is not None:
            available = rid in allow_set
            if not available:
                reason = "interface_not_declared_available"

        interface_detail = None
        if rid in app_interfaces:
            interface_detail = str(app_interfaces[rid])
        elif isinstance(meta.get("interface_detail"), str):
            interface_detail = meta["interface_detail"]

        latency_raw = meta.get("typical_latency_ms")
        typical_latency = float(latency_raw) if isinstance(latency_raw, (int, float)) else None

        candidates.append(
            RungCandidate(
                rung_id=rid,
                label=str(meta.get("label") or rid),
                rank=pos,
                source=rung_source,
                structured=is_structured,
                is_screen_fallback=is_fallback,
                available=available,
                unavailable_reason=reason,
                interface_detail=interface_detail,
                command_hint=str(meta["command_hint"]) if isinstance(meta.get("command_hint"), str) else None,
                typical_latency_ms=typical_latency,
                metadata={
                    k: v
                    for k, v in meta.items()
                    if k
                    not in {
                        "label",
                        "structured",
                        "is_screen_fallback",
                        "command_hint",
                        "typical_latency_ms",
                        "interface_detail",
                    }
                },
            )
        )

    if structured_first:
        # Enforce structured rungs strictly ahead of screen fallback rungs while preserving relative DATA order.
        candidates.sort(key=lambda c: (1 if c.is_screen_fallback else 0, c.rank))

    selected: RungCandidate | None = None
    fallback_reasons: list[dict[str, str]] = []

    for c in candidates:
        if c.available:
            selected = c
            break
        fallback_reasons.append({"rung_id": c.rung_id, "reason": c.unavailable_reason or "unavailable"})

    if selected is None:
        # Last-resort synthesized fallback if caller disabled every single rung including screen_pixel.
        meta = rungs_table.get(screen_rung_id, {})
        selected = RungCandidate(
            rung_id=screen_rung_id,
            label=str(meta.get("label") or "Screen / Pixel Vision Control (Fallback Only)"),
            rank=len(candidates),
            source="policy_fallback",
            structured=False,
            is_screen_fallback=True,
            available=False,
            unavailable_reason="all_rungs_unavailable",
            command_hint=str(meta.get("command_hint") or ""),
            typical_latency_ms=float(meta["typical_latency_ms"])
            if isinstance(meta.get("typical_latency_ms"), (int, float))
            else None,
        )

    rationale = (
        str(app_row.get("rationale"))
        if app_row and isinstance(app_row.get("rationale"), str)
        else (
            str(domain_row.get("rationale"))
            if isinstance(domain_row.get("rationale"), str)
            else "Structured interfaces run before screen pixel control."
        )
    )
    resolve_ms = round((time.perf_counter() - t0) * 1000.0, 4)

    return LadderResolution(
        task=str(task or ""),
        domain=resolved_domain,
        app=app_key or (app.strip() if isinstance(app, str) and app.strip() else None),
        matched_patterns=tuple(matched_patterns),
        selected=selected,
        ordered_rungs=tuple(candidates),
        used_fallback_to_screen=selected.is_screen_fallback,
        fallback_reasons=tuple(fallback_reasons),
        rationale=rationale,
        resolve_ms=resolve_ms,
    )


def _interpret_handler_result(raw: Any) -> tuple[bool, Any, str | None]:
    """Normalize handler return values.

    Handlers may return:
    - a dict with explicit `{"ok": False, "error": ...}` to trigger ladder fallback,
    - a tuple `(ok_bool, payload)` if the caller prefers explicit status tuples,
    - any other value (treated as success).
    """
    if isinstance(raw, Mapping) and "ok" in raw:
        ok = bool(raw["ok"])
        err = None if ok else str(raw.get("error") or "handler_returned_not_ok")
        return ok, raw, err
    return True, raw, None


def execute_with_ladder(
    task: str,
    handlers: Mapping[str, Callable[..., Any]],
    *,
    domain: str | None = None,
    app: str | None = None,
    available_interfaces: Mapping[str, bool] | Iterable[str] | None = None,
    extra_rungs: Iterable[Mapping[str, Any]] | None = None,
    config: Mapping[str, Any] | None = None,
) -> ExecutionOutcome:
    """Execute `task` by walking the resolved DATA ladder in priority order.

    Tries available structured handlers FIRST; falls back to lower rungs (and
    ultimately `screen_pixel`) ONLY when no higher handler is available or when
    every higher structured handler fails.
    """
    t_total = time.perf_counter()
    # If caller didn't pass available_interfaces, infer availability from declared handlers.
    inferred_avail = available_interfaces if available_interfaces is not None else set(handlers.keys())
    resolution = resolve_ladder(
        task,
        domain=domain,
        app=app,
        available_interfaces=inferred_avail,
        extra_rungs=extra_rungs,
        config=config,
    )

    attempts: list[ExecutionAttempt] = []
    for candidate in resolution.ordered_rungs:
        if not candidate.available:
            continue
        fn = handlers.get(candidate.rung_id)
        if fn is None:
            attempts.append(
                ExecutionAttempt(
                    rung_id=candidate.rung_id,
                    structured=candidate.structured,
                    is_screen_fallback=candidate.is_screen_fallback,
                    ok=False,
                    duration_ms=0.0,
                    error="no_handler_registered",
                )
            )
            continue
        t0 = time.perf_counter()
        try:
            raw = fn(task, candidate)
            ok, output, err = _interpret_handler_result(raw)
        except Exception as exc:  # noqa: BLE001
            ok, output, err = False, None, f"{type(exc).__name__}: {exc}"
        dur_ms = round((time.perf_counter() - t0) * 1000.0, 4)
        attempts.append(
            ExecutionAttempt(
                rung_id=candidate.rung_id,
                structured=candidate.structured,
                is_screen_fallback=candidate.is_screen_fallback,
                ok=ok,
                duration_ms=dur_ms,
                output=output,
                error=err,
            )
        )
        if ok:
            return ExecutionOutcome(
                resolution=resolution,
                executed_rung_id=candidate.rung_id,
                used_fallback_to_screen=candidate.is_screen_fallback,
                ok=True,
                output=output,
                attempts=tuple(attempts),
                total_ms=round((time.perf_counter() - t_total) * 1000.0, 4),
            )

    return ExecutionOutcome(
        resolution=resolution,
        executed_rung_id=None,
        used_fallback_to_screen=any(a.is_screen_fallback for a in attempts),
        ok=False,
        output=None,
        attempts=tuple(attempts),
        total_ms=round((time.perf_counter() - t_total) * 1000.0, 4),
    )


async def execute_with_ladder_async(
    task: str,
    handlers: Mapping[str, Callable[..., Any]],
    *,
    domain: str | None = None,
    app: str | None = None,
    available_interfaces: Mapping[str, bool] | Iterable[str] | None = None,
    extra_rungs: Iterable[Mapping[str, Any]] | None = None,
    config: Mapping[str, Any] | None = None,
) -> ExecutionOutcome:
    """Async counterpart to `execute_with_ladder` (supports both sync and async handlers)."""
    t_total = time.perf_counter()
    inferred_avail = available_interfaces if available_interfaces is not None else set(handlers.keys())
    resolution = resolve_ladder(
        task,
        domain=domain,
        app=app,
        available_interfaces=inferred_avail,
        extra_rungs=extra_rungs,
        config=config,
    )

    attempts: list[ExecutionAttempt] = []
    for candidate in resolution.ordered_rungs:
        if not candidate.available:
            continue
        fn = handlers.get(candidate.rung_id)
        if fn is None:
            attempts.append(
                ExecutionAttempt(
                    rung_id=candidate.rung_id,
                    structured=candidate.structured,
                    is_screen_fallback=candidate.is_screen_fallback,
                    ok=False,
                    duration_ms=0.0,
                    error="no_handler_registered",
                )
            )
            continue
        t0 = time.perf_counter()
        try:
            raw = fn(task, candidate)
            if inspect.isawaitable(raw):
                raw = await raw
            ok, output, err = _interpret_handler_result(raw)
        except Exception as exc:  # noqa: BLE001
            ok, output, err = False, None, f"{type(exc).__name__}: {exc}"
        dur_ms = round((time.perf_counter() - t0) * 1000.0, 4)
        attempts.append(
            ExecutionAttempt(
                rung_id=candidate.rung_id,
                structured=candidate.structured,
                is_screen_fallback=candidate.is_screen_fallback,
                ok=ok,
                duration_ms=dur_ms,
                output=output,
                error=err,
            )
        )
        if ok:
            return ExecutionOutcome(
                resolution=resolution,
                executed_rung_id=candidate.rung_id,
                used_fallback_to_screen=candidate.is_screen_fallback,
                ok=True,
                output=output,
                attempts=tuple(attempts),
                total_ms=round((time.perf_counter() - t_total) * 1000.0, 4),
            )

    return ExecutionOutcome(
        resolution=resolution,
        executed_rung_id=None,
        used_fallback_to_screen=any(a.is_screen_fallback for a in attempts),
        ok=False,
        output=None,
        attempts=tuple(attempts),
        total_ms=round((time.perf_counter() - t_total) * 1000.0, 4),
    )


def planner_ladder_hint(
    task: str,
    *,
    domain: str | None = None,
    app: str | None = None,
    available_interfaces: Mapping[str, bool] | Iterable[str] | None = None,
    failed_rungs: Iterable[str] | None = None,
    extra_rungs: Iterable[Mapping[str, Any]] | None = None,
    config: Mapping[str, Any] | None = None,
) -> str:
    """Format a concise, KV-cache-friendly DATA hint for the action planner prompt."""
    cfg = config if isinstance(config, Mapping) else load_ladder_config()
    guidance = cfg.get("planner_guidance") if isinstance(cfg.get("planner_guidance"), Mapping) else {}
    res = resolve_ladder(
        task,
        domain=domain,
        app=app,
        available_interfaces=available_interfaces,
        failed_rungs=failed_rungs,
        extra_rungs=extra_rungs,
        config=cfg,
    )
    header = str(guidance.get("header") or "Action Execution Ladder (structured interfaces BEFORE screen pixels):")
    ordered_ids = " -> ".join(r.rung_id for r in res.ordered_rungs)
    if res.used_fallback_to_screen:
        fallback_summary = (
            ", ".join(f"{r['rung_id']}={r['reason']}" for r in res.fallback_reasons)
            or "no structured interface declared"
        )
        tpl = str(
            guidance.get("fallback_rule")
            or "No structured interface is available ({fallback_summary}); screen fallback ({selected_id}) is authorized."
        )
        body = tpl.format(
            selected_id=res.selected.rung_id,
            selected_label=res.selected.label,
            ordered_ids=ordered_ids,
            fallback_summary=fallback_summary,
            domain=res.domain,
        )
    else:
        tpl = str(
            guidance.get("structured_rule")
            or "Prefer {selected_label} ({selected_id}) first; ordered ladder: {ordered_ids}."
        )
        body = tpl.format(
            selected_id=res.selected.rung_id,
            selected_label=res.selected.label,
            ordered_ids=ordered_ids,
            domain=res.domain,
        )
    return f"{header} {body}"
