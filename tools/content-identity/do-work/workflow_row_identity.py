"""BLAKE3-256 stored workflow row identity & judgement store.

Replaces legacy MD5 judgement keys with canonical BLAKE3-256 digests.
Fails closed on any MD5 key supplied to new writes or lookups, validates
canonical BLAKE3 hex keys against definition bytes, and provides audited
one-shot migration from legacy 32-hex MD5 judgement folders/rows to 64-hex
BLAKE3 keys with provenance receipts and atomic JSON persistence.
"""

from __future__ import annotations

import json
import os
import re
import tempfile
from pathlib import Path
from typing import Any

from blake3 import blake3

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "workflow-row-identity-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None
_HEX_RE = re.compile(r"^[0-9a-f]+$")


class RowIdentityError(ValueError):
    """Raised fail-closed when a workflow row key violates BLAKE3 identity policy."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_row_identity_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def canonical_definition_bytes(definition: str | bytes | dict[str, Any]) -> bytes:
    """Serialize a workflow definition deterministically to UTF-8 bytes."""
    if isinstance(definition, bytes):
        return definition
    if isinstance(definition, str):
        return definition.encode("utf-8")
    return json.dumps(definition, sort_keys=True, separators=(",", ":")).encode("utf-8")


def blake3_hex(definition: str | bytes | dict[str, Any]) -> str:
    """Compute the canonical 64-char lowercase BLAKE3-256 hex digest."""
    return blake3(canonical_definition_bytes(definition)).hexdigest()


class WorkflowRowIdentityStore:
    """Decide-once BLAKE3 judgement store refusing legacy MD5 keys fail-closed."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_row_identity_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._canonical_len: int = int(self.policy["canonical_hex_length"])
        self._legacy_md5_len: int = int(self.policy["legacy_md5_hex_length"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._judgements: dict[tuple[str, str], dict[str, Any]] = {}
        self._legacy_map: dict[tuple[str, str], str] = {}
        self._revision: int = 0
        self._digest: str = ""

        if self.store_path is not None and self.store_path.exists():
            self.load()
        else:
            self._rebuild_digest()

    @property
    def digest(self) -> str:
        return self._digest

    def _validate_blake3_key(self, key: str) -> None:
        if len(key) == self._legacy_md5_len and _HEX_RE.match(key):
            raise RowIdentityError(
                self._reasons["legacy_md5_rejected"],
                code="legacy_md5_rejected",
                details={"key": key, "length": len(key)},
            )
        if len(key) != self._canonical_len or not _HEX_RE.match(key):
            raise RowIdentityError(
                self._reasons["invalid_blake3_key"],
                code="invalid_blake3_key",
                details={"key": key, "expected_length": self._canonical_len},
            )

    def _rebuild_digest(self) -> None:
        ordered = [self._judgements[k] for k in sorted(self._judgements)]
        self._digest = blake3_hex(ordered)

    def record_judgement(
        self,
        *,
        workflow_id: str,
        definition: str | bytes | dict[str, Any],
        verdict: str,
        judged_at: str,
        supplied_key: str | None = None,
        migrated_from_legacy_key: str = "",
        persist: bool = True,
    ) -> dict[str, Any]:
        """Store a row judgement keyed strictly by canonical BLAKE3-256."""
        computed = blake3_hex(definition)
        if supplied_key is not None:
            self._validate_blake3_key(supplied_key)
            if supplied_key != computed:
                raise RowIdentityError(
                    self._reasons["digest_mismatch"],
                    code="digest_mismatch",
                    details={"supplied_key": supplied_key, "computed_key": computed},
                )
        row = {
            "workflow_id": workflow_id,
            "hash_algorithm": "blake3",
            "blake3_key": computed,
            "verdict": verdict,
            "judged_at": judged_at,
            "migrated_from_legacy_key": migrated_from_legacy_key,
        }
        self._judgements[(workflow_id, computed)] = row
        self._revision += 1
        self._rebuild_digest()
        if persist and self.store_path is not None:
            self.save()
        return row

    def get_judgement(self, workflow_id: str, blake3_key: str) -> dict[str, Any]:
        """O(1) lookup by (workflow_id, blake3_key); rejects MD5 keys fail-closed."""
        self._validate_blake3_key(blake3_key)
        row = self._judgements.get((workflow_id, blake3_key))
        if row is None:
            raise RowIdentityError(
                self._reasons["unknown_judgement"],
                code="unknown_judgement",
                details={"workflow_id": workflow_id, "blake3_key": blake3_key},
            )
        return dict(row)

    def migrate_legacy_entry(
        self,
        *,
        workflow_id: str,
        legacy_md5_key: str,
        definition: str | bytes | dict[str, Any],
        verdict: str,
        judged_at: str,
        persist: bool = True,
    ) -> dict[str, Any]:
        """One-shot audited migration from a 32-char legacy MD5 key to BLAKE3-256."""
        if len(legacy_md5_key) != self._legacy_md5_len or not _HEX_RE.match(legacy_md5_key):
            raise RowIdentityError(
                self._reasons["invalid_legacy_key"],
                code="invalid_legacy_key",
                details={"legacy_md5_key": legacy_md5_key},
            )
        row = self.record_judgement(
            workflow_id=workflow_id,
            definition=definition,
            verdict=verdict,
            judged_at=judged_at,
            migrated_from_legacy_key=legacy_md5_key,
            persist=False,
        )
        self._legacy_map[(workflow_id, legacy_md5_key)] = row["blake3_key"]
        if persist and self.store_path is not None:
            self.save()
        return row

    def lookup_migrated_key(self, workflow_id: str, legacy_md5_key: str) -> str | None:
        """O(1) audit lookup returning the new BLAKE3 key for a migrated legacy MD5 key."""
        return self._legacy_map.get((workflow_id, legacy_md5_key))

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "revision": self._revision,
            "digest": self._digest,
            "judgements": [self._judgements[k] for k in sorted(self._judgements)],
            "legacy_migrations": [
                {"workflow_id": wf, "legacy_md5_key": old, "blake3_key": new}
                for (wf, old), new in sorted(self._legacy_map.items())
            ],
        }
        raw = json.dumps(payload, indent=2, sort_keys=True) + "\n"
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), prefix=".b3row-", suffix=".tmp")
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
        self._judgements = {}
        for row in payload.get("judgements", []):
            key = str(row["blake3_key"])
            self._validate_blake3_key(key)
            self._judgements[(str(row["workflow_id"]), key)] = dict(row)
        self._legacy_map = {
            (str(m["workflow_id"]), str(m["legacy_md5_key"])): str(m["blake3_key"])
            for m in payload.get("legacy_migrations", [])
        }
        self._rebuild_digest()
