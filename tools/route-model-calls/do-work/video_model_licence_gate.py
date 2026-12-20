"""V75-A: Durable open-DATA video-model licence, weights-terms, and no-download gate.

Loads recorded model-repo metadata from open DATA, enforces zero automatic weight
downloads fail-closed, validates jurisdiction, revenue thresholds, code/weights
licences, and local hardware backend compatibility in O(1) sub-1 ms.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_CATALOGUE_PATH = _TOOL_ROOT / "read-data" / "video-model-catalogue.json"
_CATALOGUE_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class VideoModelGateError(ValueError):
    """Raised fail-closed when a weight download or disallowed model usage is requested."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_video_model_catalogue(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CATALOGUE_CACHE
    target = Path(path) if path is not None else DEFAULT_CATALOGUE_PATH
    mtime = target.stat().st_mtime
    if _CATALOGUE_CACHE is not None and _CATALOGUE_CACHE[0] == target and _CATALOGUE_CACHE[1] == mtime:
        return _CATALOGUE_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CATALOGUE_CACHE = (target, mtime, data)
    return data


class VideoModelLicenceGate:
    """Decide-once indexed model licence & hardware-backend evaluator with zero weight downloads."""

    def __init__(self, *, catalogue_path: str | os.PathLike[str] | None = None) -> None:
        self.catalogue = load_video_model_catalogue(catalogue_path)
        self._reasons: dict[str, str] = self.catalogue["reason_codes"]
        self._allow_download = bool(self.catalogue.get("allow_weight_download", False))
        self._required_fields = tuple(self.catalogue["required_entry_fields"])
        self._permissive = frozenset(self.catalogue["permissive_code_licences"])

        self._by_id: dict[str, dict[str, Any]] = {}
        self._by_backend: dict[str, list[str]] = {}
        for entry in self.catalogue.get("models", ()):
            self._validate_and_index(entry)

        serializable = [
            {
                **r,
                "excluded_jurisdictions": sorted(r["excluded_jurisdictions"]),
                "supported_backends": sorted(r["supported_backends"]),
            }
            for r in sorted(self._by_id.values(), key=lambda item: item["model_id"])
        ]
        self._catalogue_digest = hashlib.sha256(
            json.dumps(serializable, sort_keys=True, separators=(",", ":")).encode("utf-8")
        ).hexdigest()

    @property
    def model_count(self) -> int:
        return len(self._by_id)

    @property
    def catalogue_digest(self) -> str:
        return self._catalogue_digest

    def _validate_and_index(self, entry: dict[str, Any]) -> None:
        for req in self._required_fields:
            if req not in entry or entry[req] is None or (isinstance(entry[req], str) and not entry[req].strip()):
                raise VideoModelGateError(
                    self._reasons["missing_entry_field"],
                    code="missing_entry_field",
                    details={"missing_field": req, "model_id": entry.get("model_id")},
                )
        if not self._allow_download and bool(entry.get("weights_downloaded")):
            raise VideoModelGateError(
                self._reasons["weights_downloaded_violation"],
                code="weights_downloaded_violation",
                details={"model_id": entry["model_id"]},
            )
        mid = str(entry["model_id"]).strip().casefold()
        normalized = {
            "model_id": mid,
            "repo_ref": str(entry.get("repo_ref") or ""),
            "code_licence": str(entry["code_licence"]).strip(),
            "weights_terms": str(entry["weights_terms"]).strip(),
            "weights_commercial_ok": bool(entry.get("weights_commercial_ok", False)),
            "excluded_jurisdictions": frozenset(str(j).strip().upper() for j in entry.get("excluded_jurisdictions", ())),
            "revenue_threshold_usd": entry.get("revenue_threshold_usd"),
            "local_accelerator_status": str(entry["local_accelerator_status"]).strip(),
            "supported_backends": frozenset(str(b).strip().casefold() for b in entry.get("supported_backends", ())),
            "weights_downloaded": bool(entry["weights_downloaded"]),
            "recorded_at": str(entry["recorded_at"]).strip(),
        }
        self._by_id[mid] = normalized
        for backend in normalized["supported_backends"]:
            self._by_backend.setdefault(backend, []).append(mid)

    def assert_no_weights_downloaded(self) -> dict[str, Any]:
        """Confirm every catalogue entry has weights_downloaded=False."""
        downloaded = [m["model_id"] for m in self._by_id.values() if m["weights_downloaded"]]
        if downloaded:
            raise VideoModelGateError(
                self._reasons["weights_downloaded_violation"],
                code="weights_downloaded_violation",
                details={"downloaded_models": downloaded},
            )
        return {
            "ok": True,
            "model_count": len(self._by_id),
            "weights_downloaded_count": 0,
            "catalogue_digest": self._catalogue_digest,
        }

    def evaluate_candidate(
        self,
        *,
        model_id: str,
        target_backend: str,
        jurisdiction: str = "US",
        annual_revenue_usd: int = 0,
        request_weight_download: bool = False,
        require_commercial_clear: bool = True,
    ) -> dict[str, Any]:
        """Evaluate licence, weights terms, hardware backend, and no-download policy in O(1)."""
        if request_weight_download and not self._allow_download:
            raise VideoModelGateError(
                self._reasons["weight_download_blocked"],
                code="weight_download_blocked",
                details={"model_id": model_id},
            )
        mid = str(model_id or "").strip().casefold()
        row = self._by_id.get(mid)
        if row is None:
            raise VideoModelGateError(
                self._reasons["unknown_model_id"],
                code="unknown_model_id",
                details={"model_id": mid},
            )
        jur = str(jurisdiction or "").strip().upper()
        if jur in row["excluded_jurisdictions"]:
            raise VideoModelGateError(
                self._reasons["jurisdiction_excluded"],
                code="jurisdiction_excluded",
                details={"model_id": mid, "jurisdiction": jur},
            )
        rev_cap = row["revenue_threshold_usd"]
        if rev_cap is not None and int(annual_revenue_usd) > int(rev_cap):
            raise VideoModelGateError(
                self._reasons["revenue_threshold_exceeded"],
                code="revenue_threshold_exceeded",
                details={"model_id": mid, "annual_revenue_usd": annual_revenue_usd, "threshold_usd": rev_cap},
            )
        if require_commercial_clear and (
            row["code_licence"] not in self._permissive or not row["weights_commercial_ok"]
        ):
            raise VideoModelGateError(
                self._reasons["unverified_licence"],
                code="unverified_licence",
                details={"model_id": mid, "code_licence": row["code_licence"], "weights_terms": row["weights_terms"]},
            )
        backend = str(target_backend or "").strip().casefold()
        if backend not in row["supported_backends"]:
            raise VideoModelGateError(
                self._reasons["hardware_unsupported"],
                code="hardware_unsupported",
                details={"model_id": mid, "target_backend": backend, "supported_backends": sorted(row["supported_backends"])},
            )
        return {
            "eligible": True,
            "model_id": mid,
            "code_licence": row["code_licence"],
            "weights_terms": row["weights_terms"],
            "target_backend": backend,
            "weights_downloaded": False,
            "catalogue_digest": self._catalogue_digest,
        }

    def list_models_for_backend(self, backend: str) -> list[str]:
        return sorted(self._by_backend.get(str(backend).strip().casefold(), ()))
