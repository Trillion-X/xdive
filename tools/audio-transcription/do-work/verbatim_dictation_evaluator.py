"""Generic 20-clip verbatim dictation benchmark evaluator (WER, fillers, reversals).

Measures word error rate (WER), filler-removal precision/recall/F1,
self-correction/reversal handling accuracy, and streaming-vs-full-file
parity over an open-DATA 20-clip corpus. Uses pre-tokenized references for
sub-millisecond scoring and persists evaluation summaries atomically.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "verbatim-dictation-benchmark-20.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class DictationBenchmarkError(ValueError):
    """Raised fail-closed on corpus deficiency, empty hypothesis, or failed streaming parity."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_dictation_benchmark_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _tokenize(text: str) -> tuple[str, ...]:
    cleaned = "".join(ch if (ch.isalnum() or ch.isspace()) else " " for ch in text.casefold())
    return tuple(cleaned.split())


def _word_edit_distance(ref: tuple[str, ...], hyp: tuple[str, ...]) -> int:
    if ref == hyp:
        return 0
    n, m = len(ref), len(hyp)
    if n == 0:
        return m
    if m == 0:
        return n
    prev = list(range(m + 1))
    for i in range(1, n + 1):
        r_tok = ref[i - 1]
        cur = [i] + [0] * m
        for j in range(1, m + 1):
            cost = 0 if r_tok == hyp[j - 1] else 1
            a = prev[j] + 1
            b = cur[j - 1] + 1
            c = prev[j - 1] + cost
            cur[j] = a if a <= b and a <= c else (b if b <= c else c)
        prev = cur
    return prev[m]


class VerbatimDictationEvaluator:
    """Decide-once pre-tokenized 20-clip dictation scorer and parity gate."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_dictation_benchmark_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._required_count: int = int(self.policy["required_case_count"])
        self._max_delta: float = float(self.policy["max_streaming_vs_fullfile_wer_delta"])
        self._fillers: frozenset[str] = frozenset(str(f).casefold() for f in self.policy["filler_tokens"])
        self.store_path = Path(store_path) if store_path is not None else None

        clips = self.policy["clips"]
        if len(clips) < self._required_count:
            raise DictationBenchmarkError(
                self._reasons["insufficient_benchmark_cases"],
                code="insufficient_benchmark_cases",
                details={"found": len(clips), "required": self._required_count},
            )

        # Pre-tokenize references once at init (decide-once)
        self._clips: dict[str, dict[str, Any]] = {}
        for c in clips:
            cid = str(c["clip_id"])
            raw_toks = _tokenize(str(c["raw_spoken"]))
            ref_toks = _tokenize(str(c["clean_reference"]))
            exp_fillers = tuple(str(x).casefold() for x in c.get("expected_fillers", ()))
            rev_target = c.get("reversal_expected_target")
            self._clips[cid] = {
                "clip_id": cid,
                "category": str(c["category"]),
                "raw_tokens": raw_toks,
                "ref_tokens": ref_toks,
                "expected_fillers": exp_fillers,
                "reversal_target": str(rev_target).casefold() if rev_target else None,
            }

        self._runs: list[dict[str, Any]] = []
        self._digest: str = hashlib.sha256(b"verbatim-dictation-genesis").hexdigest()
        if self.store_path is not None and self.store_path.exists():
            self.load()

    @property
    def clip_ids(self) -> tuple[str, ...]:
        return tuple(self._clips.keys())

    @property
    def digest(self) -> str:
        return self._digest

    def score_clip(self, clip_id: str, hypothesis: str) -> dict[str, Any]:
        """Score a single dictation clip for WER, filler removal, and reversal accuracy."""
        clip = self._clips.get(clip_id)
        if clip is None:
            raise DictationBenchmarkError(
                self._reasons["unknown_case_id"],
                code="unknown_case_id",
                details={"clip_id": clip_id},
            )
        hyp_toks = _tokenize(hypothesis)
        if not hyp_toks:
            raise DictationBenchmarkError(
                self._reasons["empty_transcript"],
                code="empty_transcript",
                details={"clip_id": clip_id},
            )
        ref_toks = clip["ref_tokens"]
        edits = _word_edit_distance(ref_toks, hyp_toks)
        wer = edits / max(1, len(ref_toks))

        # Filler removal counts
        hyp_filler_count = sum(1 for t in hyp_toks if t in self._fillers)
        exp_filler_count = len(clip["expected_fillers"])
        removed_fillers = max(0, exp_filler_count - hyp_filler_count)

        # Reversal / self-correction resolution
        rev_target = clip["reversal_target"]
        reversal_ok: bool | None = None
        if rev_target is not None:
            reversal_ok = rev_target in hyp_toks and (hyp_toks == ref_toks)

        return {
            "clip_id": clip_id,
            "edits": edits,
            "ref_words": len(ref_toks),
            "wer": round(wer, 6),
            "expected_fillers": exp_filler_count,
            "removed_fillers": removed_fillers,
            "remaining_fillers": hyp_filler_count,
            "reversal_ok": reversal_ok,
        }

    def evaluate_run(
        self,
        *,
        engine_id: str,
        mode: str,
        hypotheses: dict[str, str],
        persist: bool = True,
    ) -> dict[str, Any]:
        """Evaluate an engine over all 20 benchmark clips and return aggregate metrics."""
        total_edits = 0
        total_ref_words = 0
        tp_fillers = 0
        fn_fillers = 0
        fp_over_removals = 0
        rev_total = 0
        rev_correct = 0

        for cid, clip in self._clips.items():
            res = self.score_clip(cid, hypotheses.get(cid, ""))
            total_edits += res["edits"]
            total_ref_words += res["ref_words"]
            tp_fillers += res["removed_fillers"]
            fn_fillers += res["remaining_fillers"]
            # Count any missing content words beyond fillers as over-removal errors
            if len(_tokenize(hypotheses.get(cid, ""))) < len(clip["ref_tokens"]):
                fp_over_removals += len(clip["ref_tokens"]) - len(_tokenize(hypotheses.get(cid, "")))
            if res["reversal_ok"] is not None:
                rev_total += 1
                if res["reversal_ok"]:
                    rev_correct += 1

        wer = round(total_edits / max(1, total_ref_words), 6)
        precision = round(tp_fillers / max(1, tp_fillers + fp_over_removals), 6)
        recall = round(tp_fillers / max(1, tp_fillers + fn_fillers), 6)
        f1 = round((2.0 * precision * recall) / max(1e-9, precision + recall), 6) if (precision + recall) > 0 else 0.0
        rev_acc = round(rev_correct / max(1, rev_total), 6)

        summary = {
            "engine_id": engine_id,
            "mode": mode,
            "clip_count": len(self._clips),
            "wer": wer,
            "filler_precision": precision,
            "filler_recall": recall,
            "filler_f1": f1,
            "reversal_accuracy": rev_acc,
        }
        self._runs.append(summary)
        raw = json.dumps(summary, sort_keys=True, separators=(",", ":")).encode("utf-8")
        self._digest = hashlib.sha256(self._digest.encode("ascii") + b"|" + raw).hexdigest()
        if persist and self.store_path is not None:
            self.save()
        return summary

    def verify_streaming_parity(
        self,
        *,
        streaming_wer: float,
        full_file_wer: float,
    ) -> dict[str, Any]:
        """Fail closed if streaming WER regresses beyond tolerance vs full-file WER."""
        delta = round(streaming_wer - full_file_wer, 6)
        if delta > self._max_delta:
            raise DictationBenchmarkError(
                self._reasons["streaming_parity_failed"],
                code="streaming_parity_failed",
                details={
                    "streaming_wer": streaming_wer,
                    "full_file_wer": full_file_wer,
                    "delta": delta,
                    "max_delta": self._max_delta,
                },
            )
        return {"parity_passed": True, "delta": delta}

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "runs": self._runs,
            "digest": self._digest,
        }
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(payload, fh, indent=2, sort_keys=True)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, self.store_path)
        except Exception:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise

    def load(self) -> None:
        if self.store_path is None or not self.store_path.exists():
            return
        raw = json.loads(self.store_path.read_text(encoding="utf-8"))
        self._runs = list(raw["runs"])
        self._digest = str(raw["digest"])
