"""V75-C: Durable copyleft licence decision ledger & fail-closed code-copy gate.

Enforces recorded licence decisions (such as method_only_no_code_copy for
copyleft sources) from open DATA, blocks unauthorized code copy or vendoring
fail-closed in O(1), allows clean-room method references, and requires an
explicit owner approval receipt to record any override.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_LEDGER_PATH = _TOOL_ROOT / "read-data" / "copyleft-licence-decision-ledger.json"
_LEDGER_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class CopyleftLicenceError(ValueError):
    """Raised fail-closed when code copy violates copyleft or unreviewed licence policy."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_licence_ledger(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _LEDGER_CACHE
    target = Path(path) if path is not None else DEFAULT_LEDGER_PATH
    mtime = target.stat().st_mtime
    if _LEDGER_CACHE is not None and _LEDGER_CACHE[0] == target and _LEDGER_CACHE[1] == mtime:
        return _LEDGER_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _LEDGER_CACHE = (target, mtime, data)
    return data


def _compute_digest(rows: list[dict[str, Any]]) -> str:
    raw = json.dumps(rows, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


class CopyleftLicenceGate:
    """Decide-once licence decision index blocking unauthorized copyleft code copies."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        ledger_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.ledger = load_licence_ledger(ledger_path)
        self._reasons: dict[str, str] = self.ledger["reason_codes"]
        self._copyleft_prefixes: tuple[str, ...] = tuple(self.ledger["copyleft_spdx_prefixes"])
        self._permissive: frozenset[str] = frozenset(self.ledger["permissive_spdx_allowlist"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._by_source: dict[str, dict[str, Any]] = {}
        self._digest: str = ""
        self._revision: int = 0

        if self.store_path is not None and self.store_path.exists():
            self.load()
        else:
            for row in self.ledger["recorded_decisions"]:
                self._by_source[str(row["source_id"])] = dict(row)
            self._rebuild_digest()

    @property
    def digest(self) -> str:
        return self._digest

    def _is_copyleft(self, spdx: str) -> bool:
        upper = spdx.upper()
        return any(upper.startswith(p.upper()) for p in self._copyleft_prefixes)

    def _rebuild_digest(self) -> None:
        ordered = [self._by_source[k] for k in sorted(self._by_source)]
        self._digest = _compute_digest(ordered)

    def evaluate(self, source_id: str, action: str) -> dict[str, Any]:
        """Evaluate whether read_method or copy_code is permitted for source_id in O(1)."""
        if action not in ("read_method", "copy_code"):
            raise CopyleftLicenceError(
                self._reasons["unknown_action"],
                code="unknown_action",
                details={"source_id": source_id, "action": action},
            )
        row = self._by_source.get(source_id)
        if row is None:
            raise CopyleftLicenceError(
                self._reasons["unknown_source_unreviewed"],
                code="unknown_source_unreviewed",
                details={"source_id": source_id, "action": action},
            )
        if action == "read_method":
            return {
                "allowed": bool(row.get("allow_method_reference", True)),
                "source_id": source_id,
                "action": action,
                "spdx_licence": row["spdx_licence"],
                "decision": row["decision"],
            }
        # action == "copy_code"
        if not row.get("allow_code_copy", False):
            raise CopyleftLicenceError(
                self._reasons["copyleft_code_copy_blocked"],
                code="copyleft_code_copy_blocked",
                details={
                    "source_id": source_id,
                    "spdx_licence": row["spdx_licence"],
                    "decision": row["decision"],
                },
            )
        if self._is_copyleft(row["spdx_licence"]) and not row.get("owner_override_recorded", False):
            raise CopyleftLicenceError(
                self._reasons["owner_override_required"],
                code="owner_override_required",
                details={"source_id": source_id, "spdx_licence": row["spdx_licence"]},
            )
        return {
            "allowed": True,
            "source_id": source_id,
            "action": action,
            "spdx_licence": row["spdx_licence"],
            "decision": row["decision"],
        }

    def record_decision(
        self,
        *,
        source_id: str,
        repository: str,
        spdx_licence: str,
        allow_code_copy: bool,
        owner_id: str | None = None,
        approval_ref: str | None = None,
        clean_room_note: str = "",
        persist: bool = True,
    ) -> dict[str, Any]:
        """Record a licence decision; copyleft allow_code_copy requires explicit owner approval."""
        is_copyleft = self._is_copyleft(spdx_licence)
        has_override = bool(owner_id and approval_ref)
        if allow_code_copy and is_copyleft and not has_override:
            raise CopyleftLicenceError(
                self._reasons["owner_override_required"],
                code="owner_override_required",
                details={"source_id": source_id, "spdx_licence": spdx_licence},
            )
        if allow_code_copy and not is_copyleft and spdx_licence not in self._permissive and not has_override:
            raise CopyleftLicenceError(
                self._reasons["owner_override_required"],
                code="owner_override_required",
                details={"source_id": source_id, "spdx_licence": spdx_licence},
            )
        row = {
            "source_id": source_id,
            "repository": repository,
            "spdx_licence": spdx_licence,
            "decision": "approved_code_copy" if allow_code_copy else "method_only_no_code_copy",
            "allow_code_copy": allow_code_copy,
            "allow_method_reference": True,
            "owner_approval_required": is_copyleft,
            "owner_override_recorded": has_override,
            "owner_id": owner_id or "",
            "approval_ref": approval_ref or "",
            "clean_room_note": clean_room_note,
        }
        self._by_source[source_id] = row
        self._revision += 1
        self._rebuild_digest()
        if persist and self.store_path is not None:
            self.save()
        return row

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "revision": self._revision,
            "digest": self._digest,
            "recorded_decisions": [self._by_source[k] for k in sorted(self._by_source)],
        }
        raw = json.dumps(payload, indent=2, sort_keys=True) + "\n"
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), prefix=".copyleft-", suffix=".tmp")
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
        if self.store_path is None or not self.store_path.exists():
            return
        data = json.loads(self.store_path.read_text(encoding="utf-8"))
        self._revision = int(data.get("revision", 0))
        self._by_source = {str(r["source_id"]): dict(r) for r in data.get("recorded_decisions", [])}
        self._rebuild_digest()
