"""Pre-copy component library licence intake & fail-closed copy gate.

Reads all policy constants, SPDX allowlists, reason codes, and seed catalog rows
from open DATA JSON. Maintains decide-once O(1) indexes by library ID, status,
and batch so reads never rescan the full catalog. Blocks copying from any
unresolved, commercial/paid, copyleft-restricted, or out-of-subset mixed library.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "component-library-licence-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class ComponentLicenceError(ValueError):
    """Raised fail-closed when a component library copy or verification violates policy."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_component_licence_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _compute_digest(rows: list[dict[str, Any]]) -> str:
    raw = json.dumps(rows, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


class ComponentLibraryLicenceGate:
    """Decide-once component library licence catalog and fail-closed copy gate."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_component_licence_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._allowed_statuses: frozenset[str] = frozenset(self.policy["allowed_statuses"])
        self._permissive: frozenset[str] = frozenset(self.policy["permissive_spdx_allowlist"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._rows: dict[str, dict[str, Any]] = {}
        self._free_subsets: dict[str, frozenset[str]] = {}
        self._by_status: dict[str, frozenset[str]] = {}
        self._by_batch: dict[str, frozenset[str]] = {}
        self._status_counts: dict[str, int] = {}
        self._revision: int = 0
        self._digest: str = ""

        if self.store_path is not None and self.store_path.exists():
            self.load()
        else:
            for row in self.policy["seed_libraries"]:
                self._rows[str(row["library_id"])] = self._normalize_row(row)
            self._rebuild_indexes()

    @property
    def digest(self) -> str:
        return self._digest

    @property
    def revision(self) -> int:
        return self._revision

    def _normalize_row(self, row: dict[str, Any]) -> dict[str, Any]:
        return {
            "library_id": str(row["library_id"]),
            "host": str(row.get("host", "")),
            "batch": str(row.get("batch", "")),
            "license_status": str(row["license_status"]),
            "spdx_expression": str(row.get("spdx_expression", "")),
            "licence_source_url": str(row.get("licence_source_url", "")),
            "verified_at": str(row.get("verified_at", "")),
            "free_subset_items": sorted(str(x) for x in row.get("free_subset_items", [])),
            "notes": str(row.get("notes", "")),
        }

    def _rebuild_indexes(self) -> None:
        status_buckets: dict[str, set[str]] = {s: set() for s in self._allowed_statuses}
        batch_buckets: dict[str, set[str]] = {}
        free_subsets: dict[str, frozenset[str]] = {}

        for lib_id, row in self._rows.items():
            st = row["license_status"]
            status_buckets.setdefault(st, set()).add(lib_id)
            batch = row["batch"]
            if batch:
                batch_buckets.setdefault(batch, set()).add(lib_id)
            free_subsets[lib_id] = frozenset(row["free_subset_items"])

        self._by_status = {k: frozenset(v) for k, v in status_buckets.items()}
        self._by_batch = {k: frozenset(v) for k, v in batch_buckets.items()}
        self._status_counts = {k: len(v) for k, v in self._by_status.items()}
        self._free_subsets = free_subsets
        ordered = [self._rows[k] for k in sorted(self._rows)]
        self._digest = _compute_digest(ordered)

    def check_copy_allowed(self, library_id: str, item_id: str | None = None) -> dict[str, Any]:
        """O(1) fail-closed check before copying from a component library."""
        row = self._rows.get(library_id)
        if row is None:
            raise ComponentLicenceError(
                self._reasons["unknown_library"],
                code="unknown_library",
                details={"library_id": library_id},
            )
        status = row["license_status"]
        if status == "unresolved":
            raise ComponentLicenceError(
                self._reasons["unresolved_licence_blocked"],
                code="unresolved_licence_blocked",
                details={"library_id": library_id, "host": row["host"]},
            )
        if status == "commercial_paid":
            raise ComponentLicenceError(
                self._reasons["commercial_paid_blocked"],
                code="commercial_paid_blocked",
                details={"library_id": library_id, "host": row["host"]},
            )
        if status == "copyleft_restricted":
            raise ComponentLicenceError(
                self._reasons["copyleft_restricted_blocked"],
                code="copyleft_restricted_blocked",
                details={"library_id": library_id, "spdx_expression": row["spdx_expression"]},
            )
        if status == "mixed_partial":
            allowed_items = self._free_subsets.get(library_id, frozenset())
            if item_id is None or item_id not in allowed_items:
                raise ComponentLicenceError(
                    self._reasons["mixed_item_not_in_free_subset"],
                    code="mixed_item_not_in_free_subset",
                    details={
                        "library_id": library_id,
                        "item_id": item_id,
                        "free_subset_count": len(allowed_items),
                    },
                )
        return {
            "allowed": True,
            "library_id": library_id,
            "item_id": item_id,
            "license_status": status,
            "spdx_expression": row["spdx_expression"],
            "licence_source_url": row["licence_source_url"],
        }

    def register_unresolved(
        self,
        *,
        library_id: str,
        host: str,
        batch: str = "",
        notes: str = "",
        persist: bool = True,
    ) -> dict[str, Any]:
        """Add an unresolved library row; it remains fail-closed until verified."""
        row = self._normalize_row(
            {
                "library_id": library_id,
                "host": host,
                "batch": batch,
                "license_status": "unresolved",
                "notes": notes,
            }
        )
        self._rows[library_id] = row
        self._revision += 1
        self._rebuild_indexes()
        if persist and self.store_path is not None:
            self.save()
        return row

    def record_verified_licence(
        self,
        *,
        library_id: str,
        host: str,
        license_status: str,
        spdx_expression: str,
        licence_source_url: str,
        verified_at: str,
        batch: str = "",
        free_subset_items: list[str] | None = None,
        notes: str = "",
        persist: bool = True,
    ) -> dict[str, Any]:
        """Record a primary-source licence verification and update O(1) indexes."""
        if license_status not in self._allowed_statuses or license_status == "unresolved":
            raise ComponentLicenceError(
                self._reasons["invalid_status"],
                code="invalid_status",
                details={"library_id": library_id, "license_status": license_status},
            )
        if not spdx_expression.strip() or not licence_source_url.strip() or not verified_at.strip():
            raise ComponentLicenceError(
                self._reasons["missing_licence_proof"],
                code="missing_licence_proof",
                details={"library_id": library_id},
            )
        if license_status == "permissive_verified" and spdx_expression not in self._permissive:
            raise ComponentLicenceError(
                self._reasons["non_permissive_spdx"],
                code="non_permissive_spdx",
                details={"library_id": library_id, "spdx_expression": spdx_expression},
            )
        row = self._normalize_row(
            {
                "library_id": library_id,
                "host": host,
                "batch": batch,
                "license_status": license_status,
                "spdx_expression": spdx_expression,
                "licence_source_url": licence_source_url,
                "verified_at": verified_at,
                "free_subset_items": free_subset_items or [],
                "notes": notes,
            }
        )
        self._rows[library_id] = row
        self._revision += 1
        self._rebuild_indexes()
        if persist and self.store_path is not None:
            self.save()
        return row

    def unresolved_ids(self, batch: str | None = None) -> frozenset[str]:
        """O(1) set lookup of unresolved library IDs (optionally intersected with batch)."""
        unresolved = self._by_status.get("unresolved", frozenset())
        if batch is None:
            return unresolved
        return unresolved & self._by_batch.get(batch, frozenset())

    def status_summary(self) -> dict[str, int]:
        """O(1) pre-computed counts per licence_status."""
        return dict(self._status_counts)

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "revision": self._revision,
            "digest": self._digest,
            "libraries": [self._rows[k] for k in sorted(self._rows)],
        }
        raw = json.dumps(payload, indent=2, sort_keys=True) + "\n"
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), prefix=".comp-lic-", suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(raw)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, self.store_path)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)

    def load(self) -> None:
        assert self.store_path is not None
        payload = json.loads(self.store_path.read_text(encoding="utf-8"))
        self._revision = int(payload.get("revision", 0))
        self._rows = {str(r["library_id"]): self._normalize_row(r) for r in payload.get("libraries", [])}
        self._rebuild_indexes()
