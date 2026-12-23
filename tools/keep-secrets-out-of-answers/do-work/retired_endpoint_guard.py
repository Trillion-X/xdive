"""V46-tl794: Retired-endpoints fail-closed egress blocker & manifest auditor.

Pre-compiles exact and wildcard suffix retired-host tables from open DATA once
on load (decide-once), blocks any outbound HTTP/WS/MCP/DNS call to a retired
host fail-closed in sub-1 ms, and audits configuration/MCP manifests for stale
retired-host references with replacement suggestions.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "retired-endpoints-egress-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class RetiredEndpointError(ValueError):
    """Raised fail-closed when a call or config targets a retired host."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_retired_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _extract_host(target: str) -> str:
    raw = target.strip()
    if not raw:
        return ""
    if "://" in raw:
        host = urlparse(raw).hostname or ""
    else:
        host = urlparse(f"https://{raw}").hostname or ""
    return host.rstrip(".").lower()


class RetiredEndpointGuard:
    """Decide-once retired-host egress blocker and stale-config auditor."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy = load_retired_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._replacement: str = str(self.policy["canonical_replacement_host"])
        self._exact_hosts: frozenset[str] = frozenset(
            h.strip().rstrip(".").lower() for h in self.policy["retired_exact_hosts"]
        )
        self._suffixes: tuple[str, ...] = tuple(
            s.strip().rstrip(".").lower() for s in self.policy["retired_wildcard_suffixes"]
        )
        self._transports: frozenset[str] = frozenset(self.policy["covered_transports"])

    def _is_retired_host(self, host: str) -> bool:
        if host in self._exact_hosts:
            return True
        for suffix in self._suffixes:
            if host.endswith(suffix):
                return True
        return False

    def check_egress(self, endpoint: str, *, transport: str = "https") -> dict[str, Any]:
        """Allow or fail-closed block an outbound call before any socket or DNS lookup."""
        if transport not in self._transports:
            raise RetiredEndpointError(
                self._reasons["unknown_transport"],
                code="unknown_transport",
                details={"transport": transport},
            )
        host = _extract_host(endpoint)
        if not host:
            raise RetiredEndpointError(
                self._reasons["invalid_endpoint_url"],
                code="invalid_endpoint_url",
                details={"endpoint": endpoint},
            )
        if self._is_retired_host(host):
            raise RetiredEndpointError(
                self._reasons["retired_host_blocked"],
                code="retired_host_blocked",
                details={
                    "blocked_host": host,
                    "transport": transport,
                    "replacement_host": self._replacement,
                },
            )
        return {
            "allowed": True,
            "host": host,
            "transport": transport,
        }

    def audit_config_endpoints(self, entries: list[dict[str, Any]]) -> dict[str, Any]:
        """Audit a list of service/MCP config rows and report any stale retired-host references."""
        findings: list[dict[str, Any]] = []
        clean_count = 0
        for row in entries:
            name = str(row.get("name") or "")
            endpoint = str(row.get("endpoint") or "")
            transport = str(row.get("transport") or "https")
            host = _extract_host(endpoint)
            if not host:
                findings.append(
                    {
                        "name": name,
                        "endpoint": endpoint,
                        "code": "invalid_endpoint_url",
                        "replacement_host": self._replacement,
                    }
                )
            elif self._is_retired_host(host):
                findings.append(
                    {
                        "name": name,
                        "endpoint": endpoint,
                        "blocked_host": host,
                        "transport": transport,
                        "code": "retired_host_blocked",
                        "replacement_host": self._replacement,
                    }
                )
            else:
                clean_count += 1
        return {
            "ok": len(findings) == 0,
            "checked_count": len(entries),
            "clean_count": clean_count,
            "findings": findings,
        }
