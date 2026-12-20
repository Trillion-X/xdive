"""V46-tl653: Open-DATA audience, funnel position, CTA placement, and product placement planner.

Validates who a video is for, where it sits in the funnel, start/middle/end/woven CTA slots, and
product placement markers from ``read-data/cta-funnel-placement-policy.json``. Emits deterministic
timeline markers and a SHA-256 verification receipt.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "cta-funnel-placement-policy.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class CtaFunnelViolationError(ValueError):
    """Raised fail-closed when audience, funnel, CTA slot, or product placement rules fail."""

    def __init__(self, message: str, *, violations: list[dict[str, Any]]) -> None:
        super().__init__(message)
        self.violations = violations


def load_cta_funnel_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


class CtaFunnelPlanner:
    """Evaluates and plans audience, funnel stage, multi-slot CTAs, and product placement."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy = load_cta_funnel_policy(policy_path)
        self._req_audience = tuple(self.policy["required_audience_fields"])
        self._awareness = frozenset(self.policy["awareness_levels"])
        self._slot_windows: dict[str, dict[str, float]] = self.policy["cta_slot_windows"]
        self._funnel_stages: dict[str, dict[str, Any]] = self.policy["funnel_stages"]
        self._placement_styles = frozenset(self.policy["product_placement_styles"])
        self._min_spacing = float(self.policy["min_cta_spacing_sec"])
        self._hook_window = float(self.policy["hook_protected_window_sec"])
        self._reasons: dict[str, str] = self.policy["reason_codes"]

    def evaluate_brief(
        self,
        *,
        piece_id: str,
        duration_sec: float,
        audience: dict[str, Any],
        funnel_stage: str,
        cta_placements: list[dict[str, Any]],
        product_placements: list[dict[str, Any]] | None = None,
        content_format: str = "educational",
        made_by: dict[str, str] | None = None,
    ) -> dict[str, Any]:
        violations: list[dict[str, Any]] = []
        if duration_sec <= 0.0:
            violations.append(
                {
                    "code": "invalid_duration",
                    "duration_sec": duration_sec,
                    "message": self._reasons["invalid_duration"],
                }
            )

        # 1. Audience validation
        for field in self._req_audience:
            val = str(audience.get(field) or "").strip()
            if not val:
                violations.append(
                    {
                        "code": "missing_audience_field",
                        "field": field,
                        "message": self._reasons["missing_audience_field"],
                    }
                )
        awareness = str(audience.get("awareness_level") or "").strip().casefold()
        if awareness and awareness not in self._awareness:
            violations.append(
                {
                    "code": "unknown_awareness_level",
                    "awareness_level": awareness,
                    "message": self._reasons["unknown_awareness_level"],
                }
            )

        # 2. Funnel stage validation
        stage_key = funnel_stage.strip().casefold()
        stage_spec = self._funnel_stages.get(stage_key)
        if stage_spec is None:
            violations.append(
                {
                    "code": "unknown_funnel_stage",
                    "funnel_stage": funnel_stage,
                    "message": self._reasons["unknown_funnel_stage"],
                }
            )
            return {
                "passed": False,
                "piece_id": piece_id,
                "funnel_stage": stage_key,
                "violations": violations,
            }

        # 3. CTA slot coverage, timing windows, spacing, and format/funnel alignment
        fmt_key = content_format.strip().casefold()
        allow_hard_sales = bool(stage_spec["allow_hard_sales_cta"]) and fmt_key != "entertainment"
        present_slots: set[str] = set()
        normalized_ctas: list[dict[str, Any]] = []

        for idx, cta in enumerate(cta_placements):
            slot = str(cta.get("slot") or "").strip().casefold()
            at_sec = float(cta.get("at_sec", -1.0))
            prompt_text = str(cta.get("text") or "").strip()
            is_hard_sales = bool(cta.get("hard_sales", False))

            if slot not in self._slot_windows:
                violations.append(
                    {
                        "code": "unknown_cta_slot",
                        "index": idx,
                        "slot": slot,
                        "message": self._reasons["unknown_cta_slot"],
                    }
                )
                continue

            present_slots.add(slot)
            if at_sec < self._hook_window:
                violations.append(
                    {
                        "code": "cta_inside_hook_window",
                        "index": idx,
                        "slot": slot,
                        "at_sec": at_sec,
                        "message": self._reasons["cta_inside_hook_window"],
                    }
                )
            elif duration_sec > 0.0:
                ratio = at_sec / duration_sec
                win = self._slot_windows[slot]
                if ratio < float(win["min_ratio"]) or ratio > float(win["max_ratio"]):
                    violations.append(
                        {
                            "code": "cta_out_of_slot_window",
                            "index": idx,
                            "slot": slot,
                            "ratio": round(ratio, 4),
                            "allowed_window": win,
                            "message": self._reasons["cta_out_of_slot_window"],
                        }
                    )

            if is_hard_sales and not allow_hard_sales:
                violations.append(
                    {
                        "code": "hard_sales_cta_disallowed",
                        "index": idx,
                        "slot": slot,
                        "funnel_stage": stage_key,
                        "content_format": fmt_key,
                        "message": self._reasons["hard_sales_cta_disallowed"],
                    }
                )

            normalized_ctas.append(
                {
                    "slot": slot,
                    "at_sec": round(at_sec, 3),
                    "text": prompt_text,
                    "hard_sales": is_hard_sales,
                }
            )

        for req_slot in stage_spec["required_cta_slots"]:
            if req_slot not in present_slots:
                violations.append(
                    {
                        "code": "missing_required_cta_slot",
                        "slot": req_slot,
                        "funnel_stage": stage_key,
                        "message": self._reasons["missing_required_cta_slot"],
                    }
                )

        # Check spacing across sorted non-woven / all CTA timestamps
        sorted_ctas = sorted(normalized_ctas, key=lambda c: c["at_sec"])
        for a, b in zip(sorted_ctas, sorted_ctas[1:]):
            if (b["at_sec"] - a["at_sec"]) < self._min_spacing:
                violations.append(
                    {
                        "code": "cta_too_close",
                        "first_slot": a["slot"],
                        "second_slot": b["slot"],
                        "gap_sec": round(b["at_sec"] - a["at_sec"], 3),
                        "min_spacing_sec": self._min_spacing,
                        "message": self._reasons["cta_too_close"],
                    }
                )

        # 4. Product placement checks
        normalized_placements: list[dict[str, Any]] = []
        require_organic = bool(stage_spec.get("require_organic_integration", True))
        for idx, pp in enumerate(product_placements or ()):
            product = str(pp.get("product") or "").strip()
            style = str(pp.get("style") or "").strip().casefold()
            at_sec = float(pp.get("at_sec", -1.0))
            organic = bool(pp.get("organic_integration", False))
            if (
                not product
                or style not in self._placement_styles
                or at_sec < 0.0
                or (duration_sec > 0.0 and at_sec > duration_sec)
                or (require_organic and not organic)
            ):
                violations.append(
                    {
                        "code": "invalid_product_placement",
                        "index": idx,
                        "product": product,
                        "style": style,
                        "message": self._reasons["invalid_product_placement"],
                    }
                )
            else:
                normalized_placements.append(
                    {
                        "product": product,
                        "style": style,
                        "at_sec": round(at_sec, 3),
                        "organic_integration": organic,
                    }
                )

        passed = len(violations) == 0
        actor = made_by or {"actor_id": "actor:system", "actor_kind": "system"}
        digest_src = json.dumps(
            {
                "piece_id": piece_id,
                "funnel_stage": stage_key,
                "audience": audience,
                "ctas": sorted_ctas,
                "product_placements": normalized_placements,
            },
            sort_keys=True,
        )
        return {
            "passed": passed,
            "piece_id": piece_id,
            "funnel_stage": stage_key,
            "content_format": fmt_key,
            "audience": dict(audience),
            "cta_markers": sorted_ctas,
            "product_placements": normalized_placements,
            "made_by": actor,
            "receipt_sha256": hashlib.sha256(digest_src.encode("utf-8")).hexdigest(),
            "violations": violations,
        }

    def enforce_brief(self, **kwargs: Any) -> dict[str, Any]:
        verdict = self.evaluate_brief(**kwargs)
        if not verdict["passed"]:
            raise CtaFunnelViolationError(
                verdict["violations"][0]["message"],
                violations=verdict["violations"],
            )
        return verdict
