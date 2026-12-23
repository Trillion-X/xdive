"""V46-tl855: Vault-only signing key gate (blocks local keychain and plaintext key leaks).

Enforces that every registered signing target resolves its signing identity
strictly by vault key name verified against synced vault names, rejecting
local keychain lookups, plaintext files, and leaked private-key material fail-closed.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "vault-signing-key-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class VaultSigningKeyError(ValueError):
    """Raised fail-closed when signing tries to read a keychain or unverified key."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_signing_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class VaultSigningKeyGate:
    """Decide-once vault-only signing credential resolver and manifest auditor."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy = load_signing_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._allowed_sources = frozenset(self.policy["allowed_key_sources"])
        self._forbidden_sources = frozenset(self.policy["forbidden_key_sources"])
        self._targets: dict[str, dict[str, Any]] = self.policy["signing_targets"]
        self._compiled_patterns: tuple[re.Pattern[str], ...] = tuple(
            re.compile(pat, re.IGNORECASE) for pat in self.policy.get("forbidden_command_patterns", [])
        )

    def _scan_command_args(self, command_args: list[str] | tuple[str, ...] | None) -> None:
        if not command_args:
            return
        joined = " ".join(command_args)
        for rx in self._compiled_patterns:
            if rx.search(joined):
                raise VaultSigningKeyError(
                    self._reasons["secret_leak_in_command"],
                    code="secret_leak_in_command",
                    details={"matched_pattern": rx.pattern},
                )

    def resolve_signing_request(
        self,
        *,
        target: str,
        key_source: str,
        vault_key_name: str,
        held_vault_names: set[str] | frozenset[str],
        command_args: list[str] | tuple[str, ...] | None = None,
    ) -> dict[str, Any]:
        """Verify a signing request uses the vault (never keychain) and return an opaque handle."""
        self._scan_command_args(command_args)

        if key_source == "keychain":
            raise VaultSigningKeyError(
                self._reasons["keychain_source_blocked"],
                code="keychain_source_blocked",
                details={"target": target, "key_source": key_source},
            )
        if key_source not in self._allowed_sources or key_source in self._forbidden_sources:
            raise VaultSigningKeyError(
                self._reasons["forbidden_key_source"],
                code="forbidden_key_source",
                details={"target": target, "key_source": key_source},
            )
        spec = self._targets.get(target)
        if spec is None:
            raise VaultSigningKeyError(
                self._reasons["unknown_signing_target"],
                code="unknown_signing_target",
                details={"target": target},
            )
        expected_key = spec["vault_key_name"]
        if vault_key_name != expected_key:
            raise VaultSigningKeyError(
                self._reasons["vault_key_name_mismatch"],
                code="vault_key_name_mismatch",
                details={"target": target, "expected": expected_key, "supplied": vault_key_name},
            )
        if vault_key_name not in held_vault_names:
            raise VaultSigningKeyError(
                self._reasons["vault_key_not_held"],
                code="vault_key_not_held",
                details={"target": target, "vault_key_name": vault_key_name},
            )

        handle_seed = f"{target}:{key_source}:{vault_key_name}".encode("utf-8")
        return {
            "approved": True,
            "target": target,
            "key_source": key_source,
            "vault_key_name": vault_key_name,
            "required_format": spec["required_format"],
            "delivery_channel": "stdin_ephemeral_handle",
            "handle_digest": hashlib.sha256(handle_seed).hexdigest(),
            "keychain_used": False,
        }

    def audit_build_manifest(
        self,
        manifest_entries: list[dict[str, Any]],
        *,
        held_vault_names: set[str] | frozenset[str],
    ) -> dict[str, Any]:
        """Audit every signing entry in a build manifest; report all keychain/vault violations."""
        approved: list[dict[str, Any]] = []
        violations: list[dict[str, Any]] = []
        for entry in manifest_entries:
            try:
                res = self.resolve_signing_request(
                    target=str(entry.get("target") or ""),
                    key_source=str(entry.get("key_source") or ""),
                    vault_key_name=str(entry.get("vault_key_name") or ""),
                    held_vault_names=held_vault_names,
                    command_args=entry.get("command_args"),
                )
                approved.append(res)
            except VaultSigningKeyError as exc:
                violations.append(
                    {
                        "target": entry.get("target"),
                        "code": exc.code,
                        "message": str(exc),
                        "details": exc.details,
                    }
                )
        return {
            "all_vault_only": len(violations) == 0 and len(approved) > 0,
            "approved_count": len(approved),
            "violation_count": len(violations),
            "approved": approved,
            "violations": violations,
        }
