"""V46-tl673: Entertainment-video overlay and end-card recipe guard.

Reads per-format overlay rules, forbidden overlay kinds, and compiled regex patterns from open
DATA in ``read-data/entertainment-overlay-policy.json``. Enforces that entertainment videos never
include website cards, domain banners, or "Book a call" sales cards, requires every overlay to
remain a removable recipe op (`remove-overlay` capable), and provides deterministic stripping into
a clean child recipe.
"""

from __future__ import annotations

import json
import os
import re
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "entertainment-overlay-policy.json"
_CACHE: tuple[Path, float, dict[str, Any], tuple[re.Pattern[str], ...]] | None = None


class ForbiddenOverlayError(ValueError):
    """Raised fail-closed when a video recipe contains an overlay disallowed for its format."""

    def __init__(self, message: str, *, violations: list[dict[str, Any]]) -> None:
        super().__init__(message)
        self.violations = violations


def load_overlay_policy(
    path: str | os.PathLike[str] | None = None,
) -> tuple[dict[str, Any], tuple[re.Pattern[str], ...]]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2], _CACHE[3]
    data = json.loads(target.read_text(encoding="utf-8"))
    compiled = tuple(
        re.compile(pat, re.IGNORECASE)
        for pat in data.get("forbidden_text_patterns_in_entertainment", ())
    )
    _CACHE = (target, mtime, data, compiled)
    return data, compiled


class EntertainmentOverlayGuard:
    """Checks and strips forbidden website / booking / sales overlays per open format policy."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy, self._forbidden_text_res = load_overlay_policy(policy_path)
        self._formats: dict[str, dict[str, Any]] = self.policy["content_formats"]
        self._forbidden_kinds = frozenset(
            k.strip().casefold() for k in self.policy.get("forbidden_overlay_kinds_in_entertainment", ())
        )

    def evaluate_overlays(
        self,
        *,
        content_format: str,
        overlays: list[dict[str, Any]],
    ) -> dict[str, Any]:
        fmt_key = content_format.strip().casefold()
        if fmt_key not in self._formats:
            return {
                "passed": False,
                "content_format": content_format,
                "violations": [
                    {
                        "code": "unknown_content_format",
                        "content_format": content_format,
                        "message": self.policy["reason_codes"]["unknown_content_format"],
                    }
                ],
            }

        fmt_rules = self._formats[fmt_key]
        require_removable = bool(fmt_rules.get("require_removable_recipe_ops", True))
        disallow_sales = not bool(fmt_rules.get("allow_sales_end_card", False))
        disallow_web = not bool(fmt_rules.get("allow_website_overlay", False))
        disallow_booking = not bool(fmt_rules.get("allow_booking_cta", False))

        violations: list[dict[str, Any]] = []
        for idx, ov in enumerate(overlays):
            ov_id = str(ov.get("overlay_id") or ov.get("id") or f"overlay-{idx}")
            kind = str(ov.get("kind") or "").strip().casefold()
            text = str(ov.get("text") or "")
            removable = bool(ov.get("removable", True)) and bool(ov.get("overlay_id") or ov.get("id"))

            if require_removable and not removable:
                violations.append(
                    {
                        "code": "non_removable_overlay",
                        "overlay_id": ov_id,
                        "message": self.policy["reason_codes"]["non_removable_overlay"],
                    }
                )

            if (disallow_sales or disallow_web or disallow_booking) and kind in self._forbidden_kinds:
                if fmt_key == "entertainment" or (
                    kind in ("sales_card", "end_card_cta", "booking_card", "qr_sales_card") and disallow_sales
                ):
                    violations.append(
                        {
                            "code": "forbidden_entertainment_overlay_kind",
                            "overlay_id": ov_id,
                            "kind": kind,
                            "message": self.policy["reason_codes"]["forbidden_entertainment_overlay_kind"],
                        }
                    )

            if fmt_key == "entertainment" and text:
                for rx in self._forbidden_text_res:
                    m = rx.search(text)
                    if m:
                        violations.append(
                            {
                                "code": "forbidden_entertainment_overlay_text",
                                "overlay_id": ov_id,
                                "matched": m.group(0),
                                "pattern": rx.pattern,
                                "message": self.policy["reason_codes"]["forbidden_entertainment_overlay_text"],
                            }
                        )
                        break

        return {
            "passed": len(violations) == 0,
            "content_format": fmt_key,
            "overlay_count": len(overlays),
            "violations": violations,
        }

    def enforce_overlays(
        self,
        *,
        content_format: str,
        overlays: list[dict[str, Any]],
    ) -> dict[str, Any]:
        verdict = self.evaluate_overlays(content_format=content_format, overlays=overlays)
        if not verdict["passed"]:
            raise ForbiddenOverlayError(
                verdict["violations"][0]["message"],
                violations=verdict["violations"],
            )
        return verdict

    def strip_forbidden_overlays(
        self,
        *,
        content_format: str,
        overlays: list[dict[str, Any]],
    ) -> dict[str, Any]:
        """Return a clean child overlay list plus exact remove-overlay ops for every stripped item."""
        verdict = self.evaluate_overlays(content_format=content_format, overlays=overlays)
        bad_ids = {
            v["overlay_id"]
            for v in verdict["violations"]
            if v["code"] in ("forbidden_entertainment_overlay_kind", "forbidden_entertainment_overlay_text")
        }
        kept: list[dict[str, Any]] = []
        remove_ops: list[dict[str, Any]] = []
        for idx, ov in enumerate(overlays):
            ov_id = str(ov.get("overlay_id") or ov.get("id") or f"overlay-{idx}")
            if ov_id in bad_ids:
                remove_ops.append({"op": "remove-overlay", "overlay_id": ov_id, "reason": "entertainment_policy"})
            else:
                kept.append(dict(ov))
        return {
            "content_format": content_format.strip().casefold(),
            "kept_overlays": kept,
            "remove_ops": remove_ops,
            "removed_count": len(remove_ops),
        }
