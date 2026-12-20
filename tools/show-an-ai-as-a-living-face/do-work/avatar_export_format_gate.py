"""Generic avatar export-format & VRM manifest intake gate.

Checks generator export capabilities from open DATA JSON and validates
glTF/VRM asset manifests (VRMC_vrm / VRM extensions + required humanoid
skeleton bones) fail-closed before an asset enters the live avatar tool.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "avatar-export-format-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class AvatarFormatGateError(ValueError):
    """Raised fail-closed when an avatar generator or asset lacks valid VRM compatibility."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_avatar_format_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class AvatarExportFormatGate:
    """Decide-once generator VRM readiness ledger & glTF/VRM manifest validator."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_avatar_format_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._vrm_extensions: frozenset[str] = frozenset(self.policy["required_vrm_extensions"])
        self._required_bones: frozenset[str] = frozenset(self.policy["required_humanoid_bones"])
        self._direct_formats: frozenset[str] = frozenset(self.policy["allowed_direct_intake_formats"])
        self._convertible_formats: frozenset[str] = frozenset(self.policy["convertible_intermediate_formats"])
        self._rejected_formats: frozenset[str] = frozenset(self.policy["rejected_static_formats"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._generators: dict[str, dict[str, Any]] = {}
        self._direct_ready_ids: frozenset[str] = frozenset()
        self._needs_conversion_ids: frozenset[str] = frozenset()
        self._digest: str = ""

        if self.store_path is not None and self.store_path.exists():
            self.load()
        else:
            for item in self.policy["generators"]:
                self._generators[str(item["generator_id"])] = dict(item)
            self._rebuild_indexes()

    @property
    def digest(self) -> str:
        return self._digest

    def _rebuild_indexes(self) -> None:
        direct: set[str] = set()
        convert: set[str] = set()
        for gid, rec in self._generators.items():
            fmts = frozenset(rec.get("native_export_formats", ()))
            if bool(rec.get("exports_vrm_natively")) and bool(fmts & self._direct_formats):
                direct.add(gid)
            elif bool(fmts & self._convertible_formats):
                convert.add(gid)
        self._direct_ready_ids = frozenset(direct)
        self._needs_conversion_ids = frozenset(convert)
        raw = json.dumps(
            [self._generators[k] for k in sorted(self._generators)],
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")
        self._digest = hashlib.sha256(raw).hexdigest()

    def register_generator(self, record: dict[str, Any], *, persist: bool = True) -> dict[str, Any]:
        gid = str(record["generator_id"]).strip()
        fmts = frozenset(record.get("native_export_formats", ()))
        exports_vrm = bool(record.get("exports_vrm_natively"))
        if exports_vrm and bool(fmts & self._direct_formats):
            verdict = "direct_vrm_ready"
        elif bool(fmts & self._convertible_formats):
            verdict = "requires_glb_to_vrm_conversion"
        else:
            verdict = "incompatible_static_only"
        stored = dict(record)
        stored["generator_id"] = gid
        stored["intake_verdict"] = verdict
        self._generators[gid] = stored
        self._rebuild_indexes()
        if persist and self.store_path is not None:
            self.save()
        return stored

    def check_generator_direct_intake(self, generator_id: str) -> dict[str, Any]:
        """O(1) fail-closed check before accepting a generator's native output directly."""
        rec = self._generators.get(generator_id)
        if rec is None:
            raise AvatarFormatGateError(
                self._reasons["unknown_generator"],
                code="unknown_generator",
                details={"generator_id": generator_id},
            )
        if generator_id in self._direct_ready_ids:
            return {
                "direct_intake_allowed": True,
                "generator_id": generator_id,
                "exports_vrm_natively": True,
                "intake_verdict": "direct_vrm_ready",
            }
        if generator_id in self._needs_conversion_ids:
            raise AvatarFormatGateError(
                self._reasons["no_native_vrm_export"],
                code="no_native_vrm_export",
                details={
                    "generator_id": generator_id,
                    "native_export_formats": list(rec.get("native_export_formats", ())),
                    "conversion_bridge": rec.get("conversion_bridge", ""),
                },
            )
        raise AvatarFormatGateError(
            self._reasons["unsupported_static_format"],
            code="unsupported_static_format",
            details={"generator_id": generator_id},
        )

    def validate_gltf_vrm_manifest(self, manifest: dict[str, Any]) -> dict[str, Any]:
        """Validate a parsed glTF/VRM JSON manifest for VRM extension + humanoid bones."""
        extensions_used = frozenset(manifest.get("extensionsUsed", ()))
        extensions_obj = manifest.get("extensions", {})
        present_ext_keys = extensions_used | frozenset(extensions_obj.keys())
        matched_vrm = present_ext_keys & self._vrm_extensions
        if not matched_vrm:
            raise AvatarFormatGateError(
                self._reasons["missing_vrm_extension"],
                code="missing_vrm_extension",
                details={"extensions_present": sorted(present_ext_keys)},
            )

        vrm_version = "vrm_1_0" if "VRMC_vrm" in matched_vrm else "vrm_0_x"
        if vrm_version == "vrm_1_0":
            vrm_block = extensions_obj.get("VRMC_vrm", {})
            bones_map = vrm_block.get("humanoid", {}).get("humanBones", {})
            present_bones = frozenset(bones_map.keys())
        else:
            vrm_block = extensions_obj.get("VRM", {})
            bone_list = vrm_block.get("humanoid", {}).get("humanBones", [])
            present_bones = frozenset(str(b.get("bone", "")) for b in bone_list if isinstance(b, dict))

        missing_bones = sorted(self._required_bones - present_bones)
        if missing_bones:
            raise AvatarFormatGateError(
                self._reasons["missing_humanoid_bones"],
                code="missing_humanoid_bones",
                details={"vrm_version": vrm_version, "missing_bones": missing_bones},
            )

        return {
            "valid": True,
            "vrm_version": vrm_version,
            "bone_count": len(present_bones),
        }

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "generators": [self._generators[k] for k in sorted(self._generators)],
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
        self._generators = {str(r["generator_id"]): dict(r) for r in raw["generators"]}
        self._rebuild_indexes()
