"""V46-tl602: Canonical short workspace address (/thing/<id>) and deep-link router.

Reads the single canonical host, path prefix, allowed resource kinds, and forbidden query keys
(such as ``ref=``) from open DATA in ``read-data/short-deep-link-policy.json``. Mints short
canonical deep links, validates incoming URLs fail-closed against unauthorized subdomains or
``ref=`` bloat, and normalizes legacy verbose review links into clean short addresses.
"""

from __future__ import annotations

import json
import os
import re
from pathlib import Path
from typing import Any
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "short-deep-link-policy.json"
_CACHE: tuple[Path, float, dict[str, Any], re.Pattern[str], re.Pattern[str]] | None = None


class InvalidAddressError(ValueError):
    """Raised fail-closed when an address violates short-URL or single-host rules."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_short_link_policy(
    path: str | os.PathLike[str] | None = None,
) -> tuple[dict[str, Any], re.Pattern[str], re.Pattern[str]]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2], _CACHE[3], _CACHE[4]
    data = json.loads(target.read_text(encoding="utf-8"))
    id_re = re.compile(data["allowed_id_pattern"])
    anchor_re = re.compile(data["allowed_anchor_pattern"])
    _CACHE = (target, mtime, data, id_re, anchor_re)
    return data, id_re, anchor_re


class ShortDeepLinkRouter:
    """Mints, resolves, and normalizes single-host /thing/<id> deep links from open DATA."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy, self._id_re, self._anchor_re = load_short_link_policy(policy_path)
        self._scheme = str(self.policy["canonical_scheme"]).strip().casefold()
        self._host = str(self.policy["canonical_host"]).strip().casefold()
        self._prefix = str(self.policy["canonical_prefix"])
        self._max_len = int(self.policy["max_url_length"])
        self._allowed_kinds = frozenset(self.policy["allowed_resource_kinds"])
        self._default_kind = str(self.policy["default_resource_kind"])
        self._allowed_query = frozenset(self.policy["allowed_query_keys"])
        self._forbidden_query = frozenset(
            k.strip().casefold() for k in self.policy["forbidden_query_keys"]
        )
        self._reasons: dict[str, str] = self.policy["reason_codes"]

    def mint_short_url(
        self,
        *,
        resource_id: str,
        resource_kind: str | None = None,
        anchor: str | None = None,
        params: dict[str, str] | None = None,
    ) -> str:
        rid = resource_id.strip()
        if not self._id_re.fullmatch(rid):
            raise InvalidAddressError(
                self._reasons["invalid_resource_id"],
                code="invalid_resource_id",
                details={"resource_id": resource_id},
            )
        kind = (resource_kind or self._default_kind).strip().casefold()
        if kind not in self._allowed_kinds:
            raise InvalidAddressError(
                self._reasons["unknown_resource_kind"],
                code="unknown_resource_kind",
                details={"resource_kind": resource_kind},
            )

        path = f"{self._prefix}{rid}" if kind == self._default_kind else f"{self._prefix}{kind}/{rid}"

        clean_params: list[tuple[str, str]] = []
        for k, v in sorted((params or {}).items()):
            kl = k.strip().casefold()
            if kl in self._forbidden_query:
                raise InvalidAddressError(
                    self._reasons["forbidden_query_param"],
                    code="forbidden_query_param",
                    details={"key": k},
                )
            if kl not in self._allowed_query:
                raise InvalidAddressError(
                    self._reasons["unknown_query_param"],
                    code="unknown_query_param",
                    details={"key": k},
                )
            clean_params.append((kl, str(v).strip()))

        frag = ""
        if anchor is not None and anchor.strip():
            frag = anchor.strip().lstrip("#")
            if not self._anchor_re.fullmatch(frag):
                raise InvalidAddressError(
                    self._reasons["invalid_anchor"],
                    code="invalid_anchor",
                    details={"anchor": anchor},
                )

        query = urlencode(clean_params) if clean_params else ""
        url = urlunsplit((self._scheme, self._host, path, query, frag))
        if len(url) > self._max_len:
            raise InvalidAddressError(
                self._reasons["url_too_long"],
                code="url_too_long",
                details={"length": len(url), "max_length": self._max_len},
            )
        return url

    def resolve_short_url(self, url: str) -> dict[str, Any]:
        raw = url.strip()
        if len(raw) > self._max_len:
            raise InvalidAddressError(
                self._reasons["url_too_long"],
                code="url_too_long",
                details={"length": len(raw), "max_length": self._max_len},
            )
        parts = urlsplit(raw)
        if parts.scheme.casefold() != self._scheme:
            raise InvalidAddressError(
                self._reasons["disallowed_scheme"],
                code="disallowed_scheme",
                details={"scheme": parts.scheme},
            )
        host = (parts.hostname or "").casefold()
        if host != self._host or parts.port is not None:
            raise InvalidAddressError(
                self._reasons["disallowed_host_or_subdomain"],
                code="disallowed_host_or_subdomain",
                details={"host": parts.netloc, "expected_host": self._host},
            )
        if not parts.path.startswith(self._prefix):
            raise InvalidAddressError(
                self._reasons["invalid_path_prefix"],
                code="invalid_path_prefix",
                details={"path": parts.path, "expected_prefix": self._prefix},
            )

        remainder = parts.path[len(self._prefix) :].strip("/")
        segments = [s for s in remainder.split("/") if s]
        if len(segments) == 1:
            kind, rid = self._default_kind, segments[0]
        elif len(segments) == 2:
            kind, rid = segments[0].casefold(), segments[1]
        else:
            raise InvalidAddressError(
                self._reasons["invalid_resource_id"],
                code="invalid_resource_id",
                details={"path": parts.path},
            )

        if kind not in self._allowed_kinds:
            raise InvalidAddressError(
                self._reasons["unknown_resource_kind"],
                code="unknown_resource_kind",
                details={"resource_kind": kind},
            )
        if not self._id_re.fullmatch(rid):
            raise InvalidAddressError(
                self._reasons["invalid_resource_id"],
                code="invalid_resource_id",
                details={"resource_id": rid},
            )

        parsed_params: dict[str, str] = {}
        for k, v in parse_qsl(parts.query, keep_blank_values=True):
            kl = k.strip().casefold()
            if kl in self._forbidden_query:
                raise InvalidAddressError(
                    self._reasons["forbidden_query_param"],
                    code="forbidden_query_param",
                    details={"key": k},
                )
            if kl not in self._allowed_query:
                raise InvalidAddressError(
                    self._reasons["unknown_query_param"],
                    code="unknown_query_param",
                    details={"key": k},
                )
            parsed_params[kl] = v

        frag = parts.fragment.strip()
        if frag and not self._anchor_re.fullmatch(frag):
            raise InvalidAddressError(
                self._reasons["invalid_anchor"],
                code="invalid_anchor",
                details={"anchor": frag},
            )

        return {
            "valid": True,
            "canonical_url": raw,
            "host": host,
            "resource_kind": kind,
            "resource_id": rid,
            "anchor": frag or None,
            "params": parsed_params,
        }

    def normalize_legacy_url(
        self,
        legacy_url: str,
        *,
        fallback_resource_id: str | None = None,
        fallback_kind: str | None = None,
    ) -> dict[str, Any]:
        """Strip subdomain/ref= bloat from a legacy review/workspace URL into a clean short link."""
        parts = urlsplit(legacy_url.strip())
        stripped_keys: list[str] = []
        kept_params: dict[str, str] = {}
        for k, v in parse_qsl(parts.query, keep_blank_values=True):
            kl = k.strip().casefold()
            if kl in self._forbidden_query or kl not in self._allowed_query:
                stripped_keys.append(k)
            else:
                kept_params[kl] = v

        segs = [s for s in parts.path.strip("/").split("/") if s]
        kind = fallback_kind or self._default_kind
        rid = fallback_resource_id
        if segs:
            if segs[0].casefold() == self._prefix.strip("/").casefold() and len(segs) >= 2:
                if len(segs) == 2:
                    rid = segs[1]
                else:
                    kind, rid = segs[1].casefold(), segs[2]
            elif len(segs) >= 2 and segs[0].casefold() in self._allowed_kinds:
                kind, rid = segs[0].casefold(), segs[1]
            elif rid is None:
                rid = segs[-1]

        if not rid:
            raise InvalidAddressError(
                self._reasons["invalid_resource_id"],
                code="invalid_resource_id",
                details={"legacy_url": legacy_url},
            )

        short_url = self.mint_short_url(
            resource_id=rid,
            resource_kind=kind,
            anchor=parts.fragment or None,
            params=kept_params or None,
        )
        return {
            "normalized_url": short_url,
            "stripped_query_keys": sorted(set(stripped_keys)),
            "rewrote_host": (parts.hostname or "").casefold() != self._host,
            "resolved": self.resolve_short_url(short_url),
        }
