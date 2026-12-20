"""V75-A: Person-named-only dead-air / pause cutter (Auto-Editor guard).

Enforces Brian & Jibran's standing rules from open DATA in `read-data/named-pause-cut.json`:
  - `grade_rule:the-persons-pauses-and-breaths-stay-at-their-recorded-length`
  - `grade_rule:speech-the-person-said-stays-unless-they-name-it`
  - `grade_rule:an-approved-part-changes-only-when-the-persons-words-ask-for-it`
  - `grade_rule:nobody-declares-what-made-a-file` (writes `<output>.made-from.json` automatically)

Any request for blanket/automatic dead-air removal, missing `named_pauses`, missing person citation,
or AI-brief/auto-trim citation raises `UnnamedPauseCutRefusedError`. Only exact `[start_ms, end_ms]`
pauses explicitly named by the person are excised; every sample outside those spans stays byte-identical.
"""

from __future__ import annotations

import hashlib
import json
import time
import wave
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

DEFAULT_POLICY_PATH = Path(__file__).resolve().parents[1] / "read-data" / "named-pause-cut.json"


class UnnamedPauseCutRefusedError(ValueError):
    """Raised whenever dead-air cutting is requested without explicit person-named pause citations."""

    def __init__(self, message: str, code: str = "auto_cut_forbidden"):
        super().__init__(message)
        self.code = code


def load_named_pause_policy(path: str | Path | None = None) -> dict[str, Any]:
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    return json.loads(target.read_text(encoding="utf-8"))


@dataclass(frozen=True)
class NamedPauseSpan:
    """One pause interval explicitly named by the person with citation to their words row."""

    start_ms: float
    end_ms: float
    citation_row_id: str
    citation_source: str = "person_prompt"
    person_words: str = ""


def validate_named_pauses(
    named_pauses: list[NamedPauseSpan | dict[str, Any]] | None,
    *,
    duration_ms: float,
    auto_trim: bool = False,
    policy: dict[str, Any] | None = None,
) -> list[NamedPauseSpan]:
    """Validate named pause spans fail-closed against `read-data/named-pause-cut.json`."""
    cfg = policy if policy is not None else load_named_pause_policy()
    refusals = cfg.get("refusal_reasons") or {}

    if auto_trim and not bool(cfg.get("allow_automatic_dead_air_cut", False)):
        raise UnnamedPauseCutRefusedError(
            str(refusals.get("auto_cut_forbidden") or "Automatic dead-air cutting is forbidden."),
            code="auto_cut_forbidden",
        )

    if not named_pauses:
        raise UnnamedPauseCutRefusedError(
            str(refusals.get("missing_named_pauses") or "No person-named pause spans were supplied."),
            code="missing_named_pauses",
        )

    require_citation = bool(cfg.get("require_person_citation", True))
    allowed_sources = {str(s).strip().lower() for s in (cfg.get("allowed_citation_sources") or ("person_prompt", "seed_row"))}
    forbidden_sources = {str(s).strip().lower() for s in (cfg.get("forbidden_citation_sources") or ("builder_brief", "lead_message"))}
    min_span_ms = float(cfg.get("min_pause_span_ms", 10.0))

    normalized: list[NamedPauseSpan] = []
    for raw in named_pauses:
        if isinstance(raw, NamedPauseSpan):
            span = raw
        elif isinstance(raw, dict):
            span = NamedPauseSpan(
                start_ms=float(raw.get("start_ms", -1.0)),
                end_ms=float(raw.get("end_ms", -1.0)),
                citation_row_id=str(raw.get("citation_row_id") or "").strip(),
                citation_source=str(raw.get("citation_source") or "").strip(),
                person_words=str(raw.get("person_words") or "").strip(),
            )
        else:
            raise UnnamedPauseCutRefusedError("Malformed pause span.", code="invalid_span")

        src_lower = span.citation_source.strip().lower()
        if src_lower in forbidden_sources:
            raise UnnamedPauseCutRefusedError(
                str(refusals.get("forbidden_citation_source") or "Forbidden citation source."),
                code="forbidden_citation_source",
            )
        if require_citation and (not span.citation_row_id or src_lower not in allowed_sources):
            raise UnnamedPauseCutRefusedError(
                str(refusals.get("missing_citation") or "Every pause cut must cite a person-authored row."),
                code="missing_citation",
            )
        if (
            span.start_ms < 0.0
            or span.end_ms > duration_ms + 1e-6
            or (span.end_ms - span.start_ms) < min_span_ms
        ):
            raise UnnamedPauseCutRefusedError(
                str(refusals.get("invalid_span") or "Named pause span out of bounds or too short."),
                code="invalid_span",
            )
        normalized.append(span)

    # Sort and verify non-overlapping
    normalized.sort(key=lambda s: (s.start_ms, s.end_ms))
    for prev, cur in zip(normalized, normalized[1:]):
        if cur.start_ms < prev.end_ms:
            raise UnnamedPauseCutRefusedError("Named pause spans must not overlap.", code="invalid_span")
    return normalized


def cut_named_pauses_wav(
    input_wav: str | Path,
    output_wav: str | Path,
    *,
    named_pauses: list[NamedPauseSpan | dict[str, Any]] | None = None,
    auto_trim: bool = False,
    policy: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Cut ONLY explicitly person-named pauses from a PCM WAV file, preserving all other samples byte-for-byte."""
    t0 = time.perf_counter()
    cfg = policy if policy is not None else load_named_pause_policy()
    in_path = Path(input_wav)
    out_path = Path(output_wav)

    with wave.open(str(in_path), "rb") as wf:
        params = wf.getparams()
        nchannels = wf.getnchannels()
        sampwidth = wf.getsampwidth()
        framerate = wf.getframerate()
        nframes = wf.getnframes()
        raw_frames = wf.readframes(nframes)

    frame_bytes = nchannels * sampwidth
    duration_ms = (nframes / float(framerate)) * 1000.0 if framerate > 0 else 0.0

    spans = validate_named_pauses(
        named_pauses,
        duration_ms=duration_ms,
        auto_trim=auto_trim,
        policy=cfg,
    )

    # Build kept byte ranges — every single sample outside named pauses is preserved byte-for-byte
    kept_chunks: list[bytes] = []
    cursor_frame = 0
    removed_frames_total = 0
    cut_receipts: list[dict[str, Any]] = []

    for span in spans:
        start_f = max(cursor_frame, min(nframes, int(round(span.start_ms * framerate / 1000.0))))
        end_f = max(start_f, min(nframes, int(round(span.end_ms * framerate / 1000.0))))
        if start_f > cursor_frame:
            kept_chunks.append(raw_frames[cursor_frame * frame_bytes : start_f * frame_bytes])
        removed_frames_total += end_f - start_f
        cut_receipts.append(
            {
                "start_ms": span.start_ms,
                "end_ms": span.end_ms,
                "start_frame": start_f,
                "end_frame": end_f,
                "citation_row_id": span.citation_row_id,
                "citation_source": span.citation_source,
                "person_words": span.person_words,
            }
        )
        cursor_frame = end_f

    if cursor_frame < nframes:
        kept_chunks.append(raw_frames[cursor_frame * frame_bytes :])

    out_bytes = b"".join(kept_chunks)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(out_path), "wb") as out_wf:
        out_wf.setparams(params)
        out_wf.writeframes(out_bytes)

    in_sha256 = hashlib.sha256(in_path.read_bytes()).hexdigest()
    out_sha256 = hashlib.sha256(out_path.read_bytes()).hexdigest()
    provenance_suffix = str(cfg.get("provenance_suffix") or ".made-from.json")
    provenance_path = Path(f"{out_path}{provenance_suffix}")
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    provenance = {
        "tool": "named-pause-cut",
        "made_at": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
        "input_file": str(in_path),
        "input_sha256": in_sha256,
        "output_file": str(out_path),
        "output_sha256": out_sha256,
        "auto_trim_allowed": False,
        "input_frames": nframes,
        "output_frames": nframes - removed_frames_total,
        "removed_frames": removed_frames_total,
        "input_duration_ms": round(duration_ms, 3),
        "output_duration_ms": round(((nframes - removed_frames_total) / float(framerate)) * 1000.0, 3),
        "cuts": cut_receipts,
        "elapsed_ms": round(elapsed_ms, 4),
    }
    provenance_path.write_text(json.dumps(provenance, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return {**provenance, "provenance_path": str(provenance_path)}
