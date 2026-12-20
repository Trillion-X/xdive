"""V69 fabrohl: real-time just-enough on-screen words synced with speech & cursor attention.

Condenses live spoken lines into a compact, glanceable on-screen cue (policy in
``read-data/realtime-visual.json``), directs the actor's cursor attention to the active target
when coordinates are supplied, and measures spoken-sample-to-pixel latency in milliseconds
against ``grade_rule:speed-one-ms-or-less`` (<= 1.0 ms).
"""

from __future__ import annotations

import json
import os
import re
import time
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Any, Callable, Iterable

_TOOL_ROOT = Path(__file__).resolve().parents[4]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "realtime-visual.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None
_SPACE_RE = re.compile(r"\s+")
_PUNCT_TRIM = " ,;:-"


def load_realtime_visual_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    """Load open BUDAG policy data from ``read-data/realtime-visual.json`` (mtime-cached)."""
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def condense_just_enough(spoken_line: str, policy: dict[str, Any] | None = None) -> str:
    """Distill a live spoken line to a compact 'just-enough' visual cue.

    Strips configured filler tokens/phrases and enforces ``max_words`` and ``max_chars``
    from ``read-data/realtime-visual.json`` while preserving meaningful tokens intact.
    """
    raw = _SPACE_RE.sub(" ", str(spoken_line or "")).strip()
    if not raw:
        return ""
    cfg = (policy or load_realtime_visual_policy()).get("just_enough", {})
    max_words = max(1, int(cfg.get("max_words", 8)))
    max_chars = max(8, int(cfg.get("max_chars", 56)))
    ellipsis = str(cfg.get("ellipsis", "…"))
    fillers = {str(w).casefold() for w in cfg.get("strip_fillers", ())}
    lead_ins = [str(p).casefold() for p in cfg.get("strip_lead_ins", ())]

    # Strip multi-word conversational lead-ins only at phrase starts (case-insensitive).
    lowered = raw.casefold()
    for phrase in lead_ins:
        prefix = phrase + " "
        if lowered.startswith(prefix):
            raw = raw[len(prefix) :].lstrip(_PUNCT_TRIM)
            lowered = raw.casefold()

    tokens = raw.split(" ")
    kept: list[str] = []
    for tok in tokens:
        cleaned = tok.strip(".,!?;:\"'()[]")
        if cleaned and cleaned.casefold() in fillers:
            continue
        kept.append(tok)
    if not kept:
        kept = tokens

    truncated = False
    if len(kept) > max_words:
        kept = kept[:max_words]
        truncated = True

    cue = " ".join(kept).strip()
    if len(cue) > max_chars:
        budget = max(1, max_chars - len(ellipsis))
        cut = cue[:budget].rstrip()
        if " " in cut and len(cut) > budget // 2:
            cut = cut.rsplit(" ", 1)[0].rstrip()
        cue = cut + ellipsis
        truncated = False
    elif truncated:
        if len(cue) + len(ellipsis) <= max_chars:
            cue = cue.rstrip(".,;:") + ellipsis
        else:
            cue = cue[: max(1, max_chars - len(ellipsis))].rstrip() + ellipsis
    return cue


def line_directs_attention(spoken_line: str, policy: dict[str, Any] | None = None) -> bool:
    """True when the spoken line carries a configured attention-directing verb."""
    cfg = (policy or load_realtime_visual_policy()).get("cursor_attention", {})
    verbs = {str(v).casefold() for v in cfg.get("attention_verbs", ())}
    if not verbs:
        return False
    for tok in str(spoken_line or "").split():
        if tok.strip(".,!?;:\"'()[]").casefold() in verbs:
            return True
    return False


@dataclass(frozen=True)
class VisualDispatchReceipt:
    agent: str
    cue: str
    op: str
    target: tuple[float, float] | None
    sample_to_pixel_ms: float
    speed_budget_ms: float
    within_one_ms: bool
    deduped: bool
    directs_attention: bool


class RealtimeVisualPresenter:
    """Streams real-time just-enough words to an actor cursor sink and measures ms vs <= 1 ms."""

    def __init__(
        self,
        cursor_sink: Any,
        *,
        policy: dict[str, Any] | None = None,
        policy_path: str | os.PathLike[str] | None = None,
        timing_dir: str | os.PathLike[str] | None = None,
        on_pixel_committed: Callable[[VisualDispatchReceipt], None] | None = None,
    ) -> None:
        self.cursor_sink = cursor_sink
        self.policy = policy if policy is not None else load_realtime_visual_policy(policy_path)
        self.timing_dir = Path(timing_dir) if timing_dir is not None else None
        self.on_pixel_committed = on_pixel_committed
        self._last_state: dict[str, tuple[str, tuple[float, float] | None]] = {}
        self.receipts: list[VisualDispatchReceipt] = []

    def present_spoken_line(
        self,
        agent: str,
        spoken_line: str,
        *,
        target: tuple[float, float] | None = None,
        sample_ts_ns: int | None = None,
        preset: str | None = None,
    ) -> VisualDispatchReceipt:
        """Condense ``spoken_line`` to just-enough words, direct cursor attention, and time it."""
        start_ns = time.perf_counter_ns() if sample_ts_ns is None else int(sample_ts_ns)
        cue = condense_just_enough(spoken_line, self.policy)
        attention = target is not None or line_directs_attention(spoken_line, self.policy)
        budget_ms = float(self.policy.get("speed_budget_ms", 1.0))
        cursor_cfg = self.policy.get("cursor_attention", {})
        stream_duration = float(cursor_cfg.get("stream_duration_s", 0.0))
        eff_preset = preset or cursor_cfg.get("default_preset")

        prev = self._last_state.get(agent)
        norm_target = (float(target[0]), float(target[1])) if target is not None else None
        if prev == (cue, norm_target) and cue:
            elapsed_ms = (time.perf_counter_ns() - start_ns) / 1_000_000.0
            receipt = VisualDispatchReceipt(
                agent=agent,
                cue=cue,
                op="noop",
                target=norm_target,
                sample_to_pixel_ms=elapsed_ms,
                speed_budget_ms=budget_ms,
                within_one_ms=elapsed_ms <= budget_ms,
                deduped=True,
                directs_attention=attention,
            )
            self.receipts.append(receipt)
            return receipt

        if norm_target is not None:
            op = "point"
            if hasattr(self.cursor_sink, "present_spoken_cue"):
                self.cursor_sink.present_spoken_cue(
                    agent,
                    cue,
                    x=norm_target[0],
                    y=norm_target[1],
                    preset=eff_preset,
                    duration=stream_duration,
                )
            else:
                self.cursor_sink.move(
                    agent,
                    norm_target[0],
                    norm_target[1],
                    cue,
                    preset=eff_preset,
                    duration=stream_duration,
                )
        else:
            op = "text"
            if hasattr(self.cursor_sink, "present_spoken_cue"):
                self.cursor_sink.present_spoken_cue(agent, cue, preset=eff_preset, duration=stream_duration)
            else:
                self.cursor_sink.say(agent, cue)

        self._last_state[agent] = (cue, norm_target)
        pixel_ns = time.perf_counter_ns()
        elapsed_ms = (pixel_ns - start_ns) / 1_000_000.0
        receipt = VisualDispatchReceipt(
            agent=agent,
            cue=cue,
            op=op,
            target=norm_target,
            sample_to_pixel_ms=elapsed_ms,
            speed_budget_ms=budget_ms,
            within_one_ms=elapsed_ms <= budget_ms,
            deduped=False,
            directs_attention=attention,
        )
        self.receipts.append(receipt)
        if self.on_pixel_committed is not None:
            self.on_pixel_committed(receipt)
        if self.timing_dir is not None:
            self._write_timing_row(receipt)
        return receipt

    def present_stream(
        self,
        agent: str,
        chunks: Iterable[tuple[str, tuple[float, float] | None]],
        *,
        preset: str | None = None,
    ) -> list[VisualDispatchReceipt]:
        """Present a stream of ``(spoken_line, target_xy_or_none)`` updates in real time."""
        out: list[VisualDispatchReceipt] = []
        for spoken, target in chunks:
            out.append(self.present_spoken_line(agent, spoken, target=target, preset=preset))
        return out

    def _write_timing_row(self, receipt: VisualDispatchReceipt) -> None:
        assert self.timing_dir is not None
        tcfg = self.policy.get("timing", {})
        folder = self.timing_dir / "timing"
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        fname = str(tcfg.get("file", "realtime-visual.jsonl"))
        row: dict[str, Any] = {
            "path": "v69-realtime-just-enough-visual",
            "written_at": datetime.now().astimezone().isoformat(timespec="milliseconds"),
            "agent": receipt.agent,
            "op": receipt.op,
            "cue_chars": len(receipt.cue),
            "cue_words": len(receipt.cue.split()) if receipt.cue else 0,
            "sample_to_pixel_ms": round(receipt.sample_to_pixel_ms, 4),
            "speed_budget_ms": receipt.speed_budget_ms,
            "within_one_ms": receipt.within_one_ms,
            "deduped": receipt.deduped,
            "directs_attention": receipt.directs_attention,
        }
        if not bool(tcfg.get("redact_words", True)):
            row["cue"] = receipt.cue
        fd = os.open(folder / fname, os.O_CREAT | os.O_APPEND | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(row, ensure_ascii=False) + "\n")
