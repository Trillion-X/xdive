"""Generic external skill source & SPDX licence verification gate.

Loads verified external skill provenance rows from open DATA JSON, enforces
fail-closed source-URL, SPDX licence verification, and target-owner checks
before allowing adoption into a local owner skill, and persists updates
atomically with a SHA-256 digest.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "skill-source-licence-ledger.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class SkillLicenceGateError(ValueError):
    """Raised fail-closed when an external skill lacks verified source or permissive licence."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_skill_licence_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class SkillSourceLicenceGate:
    """Decide-once external skill intake gate with O(1) authorization lookups."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_skill_licence_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._permissive: frozenset[str] = frozenset(self.policy["permissive_spdx_ids"])
        self._blocked: frozenset[str] = frozenset(self.policy["blocked_spdx_ids"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._skills: dict[str, dict[str, Any]] = {}
        self._eligible_ids: frozenset[str] = frozenset()
        self._digest: str = ""

        if self.store_path is not None and self.store_path.exists():
            self.load()
        else:
            for item in self.policy["skills"]:
                self._skills[str(item["skill_id"])] = dict(item)
            self._rebuild_indexes()

    @property
    def digest(self) -> str:
        return self._digest

    def _is_eligible(self, rec: dict[str, Any]) -> bool:
        url = str(rec.get("source_url", "")).strip()
        spdx = str(rec.get("spdx_licence", "")).strip()
        owner = str(rec.get("target_owner_skill", "")).strip()
        return (
            url.startswith("https://")
            and bool(rec.get("licence_verified"))
            and spdx in self._permissive
            and spdx not in self._blocked
            and bool(owner)
        )

    def _rebuild_indexes(self) -> None:
        self._eligible_ids = frozenset(
            sid for sid, rec in self._skills.items() if self._is_eligible(rec)
        )
        raw = json.dumps(
            [self._skills[k] for k in sorted(self._skills)],
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")
        self._digest = hashlib.sha256(raw).hexdigest()

    def register_skill(self, record: dict[str, Any], *, persist: bool = True) -> dict[str, Any]:
        sid = str(record["skill_id"]).strip()
        stored = dict(record)
        stored["skill_id"] = sid
        stored["decision"] = "eligible_for_adoption" if self._is_eligible(stored) else "blocked"
        self._skills[sid] = stored
        self._rebuild_indexes()
        if persist and self.store_path is not None:
            self.save()
        return stored

    def authorize_adoption(self, skill_id: str) -> dict[str, Any]:
        """O(1) fail-closed adoption authorization for an external skill."""
        rec = self._skills.get(skill_id)
        if rec is None:
            raise SkillLicenceGateError(
                self._reasons["unknown_skill"],
                code="unknown_skill",
                details={"skill_id": skill_id},
            )
        if skill_id in self._eligible_ids:
            return {
                "allowed": True,
                "skill_id": skill_id,
                "spdx_licence": rec["spdx_licence"],
                "source_url": rec["source_url"],
                "target_owner_skill": rec["target_owner_skill"],
            }

        url = str(rec.get("source_url", "")).strip()
        if not url.startswith("https://"):
            raise SkillLicenceGateError(
                self._reasons["missing_source_url"],
                code="missing_source_url",
                details={"skill_id": skill_id},
            )
        if not bool(rec.get("licence_verified")):
            raise SkillLicenceGateError(
                self._reasons["unverified_licence"],
                code="unverified_licence",
                details={"skill_id": skill_id},
            )
        spdx = str(rec.get("spdx_licence", "")).strip()
        if spdx in self._blocked or spdx not in self._permissive:
            raise SkillLicenceGateError(
                self._reasons["blocked_licence"],
                code="blocked_licence",
                details={"skill_id": skill_id, "spdx_licence": spdx},
            )
        raise SkillLicenceGateError(
            self._reasons["missing_target_owner"],
            code="missing_target_owner",
            details={"skill_id": skill_id},
        )

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "skills": [self._skills[k] for k in sorted(self._skills)],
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
        self._skills = {str(r["skill_id"]): dict(r) for r in raw["skills"]}
        self._rebuild_indexes()
