"""V46-tl550: Single-surface, non-wiping atomic settings store and surface guard.

Enforces a minimal single-tab settings schema (blocking extra tabs and unregistered
options fail-closed) and prevents silent settings wipes on restart, schema upgrade,
or partial writes via atomic write-replace, SHA-256 integrity checks, and rollback snapshots.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "settings-surface-durability-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class SettingsDurabilityError(ValueError):
    """Raised fail-closed when settings bloat or a silent wipe is attempted."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_durability_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _payload_digest(values: dict[str, Any]) -> str:
    encoded = json.dumps(values, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


class DurableSettingsGuard:
    """Single-tab schema gate + non-wiping atomic settings store with rollback snapshots."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_durability_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._schema: dict[str, dict[str, Any]] = self.policy["allowed_option_keys"]
        self._allowed_actors = frozenset(self.policy["allowed_actor_kinds"])
        self._max_tabs = int(self.policy["max_tabs"])
        self._max_snapshots = int(self.policy["max_rollback_snapshots"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._values: dict[str, Any] = {k: spec["default"] for k, spec in self._schema.items()}
        self._customized_keys: set[str] = set()
        self._revision: int = 0
        self._snapshots: list[dict[str, Any]] = []
        self._digest: str = _payload_digest(self._values)

        if self.store_path is not None and self.store_path.exists():
            self.load()

    @property
    def revision(self) -> int:
        return self._revision

    @property
    def digest(self) -> str:
        return self._digest

    def validate_surface_layout(self, *, tabs: list[str], option_keys: list[str]) -> dict[str, Any]:
        """Reject multi-tab sprawl and unregistered options fail-closed."""
        if len(tabs) > self._max_tabs:
            raise SettingsDurabilityError(
                self._reasons["multiple_tabs_blocked"],
                code="multiple_tabs_blocked",
                details={"tab_count": len(tabs), "max_tabs": self._max_tabs, "tabs": list(tabs)},
            )
        unknown = [k for k in option_keys if k not in self._schema]
        if unknown and not self.policy.get("allow_extra_unregistered_options", False):
            raise SettingsDurabilityError(
                self._reasons["extra_option_blocked"],
                code="extra_option_blocked",
                details={"unknown_options": unknown},
            )
        return {"ok": True, "tab_count": len(tabs), "option_count": len(option_keys)}

    def _validate_value(self, key: str, value: Any) -> None:
        if key not in self._schema:
            raise SettingsDurabilityError(
                self._reasons["extra_option_blocked"],
                code="extra_option_blocked",
                details={"key": key},
            )
        spec = self._schema[key]
        expected_type = spec["type"]
        if expected_type == "boolean":
            if not isinstance(value, bool):
                raise SettingsDurabilityError(
                    self._reasons["invalid_option_value"],
                    code="invalid_option_value",
                    details={"key": key, "expected": "boolean"},
                )
        elif expected_type == "string":
            if not isinstance(value, str) or not value.strip():
                raise SettingsDurabilityError(
                    self._reasons["invalid_option_value"],
                    code="invalid_option_value",
                    details={"key": key, "expected": "string"},
                )
        allowed_enum = spec.get("enum")
        if allowed_enum is not None and value not in allowed_enum:
            raise SettingsDurabilityError(
                self._reasons["invalid_option_value"],
                code="invalid_option_value",
                details={"key": key, "value": value, "allowed": allowed_enum},
            )

    def read_all(self) -> dict[str, Any]:
        """Fast decide-once read returning the verified in-memory settings dictionary."""
        return dict(self._values)

    def update(
        self,
        patch: dict[str, Any],
        *,
        actor: dict[str, Any] | None = None,
        persist: bool = True,
    ) -> dict[str, Any]:
        """Merge a validated partial patch without ever wiping untouched keys."""
        actor_row = actor or {"actor_id": "actor:default", "actor_kind": "person"}
        kind = str(actor_row.get("actor_kind") or "").strip().casefold()
        if kind not in self._allowed_actors:
            raise SettingsDurabilityError(
                self._reasons["invalid_actor_kind"],
                code="invalid_actor_kind",
                details={"actor_kind": kind},
            )
        if not patch:
            raise SettingsDurabilityError(
                self._reasons["silent_wipe_blocked"],
                code="silent_wipe_blocked",
                details={"reason": "empty_patch"},
            )
        for k, v in patch.items():
            self._validate_value(k, v)

        self._snapshots.append(
            {
                "revision": self._revision,
                "values": dict(self._values),
                "customized_keys": sorted(self._customized_keys),
                "digest": self._digest,
            }
        )
        if len(self._snapshots) > self._max_snapshots:
            self._snapshots = self._snapshots[-self._max_snapshots :]

        for k, v in patch.items():
            self._values[k] = v
            self._customized_keys.add(k)
        self._revision += 1
        self._digest = _payload_digest(self._values)

        if persist and self.store_path is not None:
            self._persist_atomic()
        return {
            "revision": self._revision,
            "digest": self._digest,
            "values": dict(self._values),
            "made_by": actor_row,
        }

    def replace_all(
        self,
        candidate: dict[str, Any],
        *,
        explicit_reset_token: str | None = None,
        actor: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        """Block full-object replacements that silently drop previously customized keys."""
        dropped = [k for k in self._customized_keys if k not in candidate]
        if (dropped or not candidate) and not (
            explicit_reset_token and len(explicit_reset_token.strip()) >= 8
        ):
            raise SettingsDurabilityError(
                self._reasons["silent_wipe_blocked"],
                code="silent_wipe_blocked",
                details={"dropped_keys": sorted(dropped)},
            )
        for k, v in candidate.items():
            self._validate_value(k, v)

        merged = {k: spec["default"] for k, spec in self._schema.items()}
        merged.update(candidate)
        self._snapshots.append(
            {
                "revision": self._revision,
                "values": dict(self._values),
                "customized_keys": sorted(self._customized_keys),
                "digest": self._digest,
            }
        )
        self._values = merged
        self._customized_keys = set(candidate.keys())
        self._revision += 1
        self._digest = _payload_digest(self._values)
        if self.store_path is not None:
            self._persist_atomic()
        return {
            "revision": self._revision,
            "digest": self._digest,
            "values": dict(self._values),
            "made_by": actor or {"actor_id": "actor:default", "actor_kind": "person"},
        }

    def _persist_atomic(self) -> None:
        assert self.store_path is not None
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        envelope = {
            "schema_version": self.policy["schema_version"],
            "revision": self._revision,
            "digest": self._digest,
            "customized_keys": sorted(self._customized_keys),
            "values": self._values,
            "snapshots": self._snapshots,
        }
        payload = json.dumps(envelope, sort_keys=True, indent=2)
        fd, tmp_name = tempfile.mkstemp(dir=str(self.store_path.parent), suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(payload)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp_name, self.store_path)
        finally:
            if os.path.exists(tmp_name):
                os.unlink(tmp_name)

    def load(self) -> dict[str, Any]:
        """Load persisted settings, recovering automatically from snapshots if top payload is corrupt."""
        assert self.store_path is not None
        raw = json.loads(self.store_path.read_text(encoding="utf-8"))
        values = raw.get("values")
        digest = raw.get("digest")
        snapshots = list(raw.get("snapshots", ()))
        if isinstance(values, dict) and _payload_digest(values) == digest:
            merged = {k: spec["default"] for k, spec in self._schema.items()}
            for k, v in values.items():
                if k in self._schema:
                    merged[k] = v
            self._values = merged
            self._customized_keys = {k for k in raw.get("customized_keys", ()) if k in self._schema}
            self._revision = int(raw.get("revision", 0))
            self._snapshots = snapshots
            self._digest = _payload_digest(self._values)
            return {"recovered_from_snapshot": False, "revision": self._revision}

        # Corrupt primary payload: recover latest verified snapshot instead of wiping to defaults
        for snap in reversed(snapshots):
            snap_vals = snap.get("values")
            if isinstance(snap_vals, dict) and _payload_digest(snap_vals) == snap.get("digest"):
                self._values = dict(snap_vals)
                self._customized_keys = set(snap.get("customized_keys", ()))
                self._revision = int(snap.get("revision", 0))
                self._snapshots = snapshots
                self._digest = _payload_digest(self._values)
                return {"recovered_from_snapshot": True, "revision": self._revision}

        raise SettingsDurabilityError(
            self._reasons["integrity_mismatch"],
            code="integrity_mismatch",
            details={"store_path": str(self.store_path)},
        )
