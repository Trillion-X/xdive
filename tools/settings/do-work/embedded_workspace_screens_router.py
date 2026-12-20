"""V46-tl608: Embedded workspace screens single-origin router & guard.

Guarantees Review, Teleprompter, and Progress (plus any configured internal
workspace screens) mount inside the single canonical workspace origin using the
shared session, blocking separate-site redirects and cross-origin detours
fail-closed in O(1) via pre-compiled mount tables.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "embedded-workspace-screens-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class EmbeddedScreenError(ValueError):
    """Raised fail-closed when a workspace screen tries to escape to a separate site."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_embedded_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _normalize_origin(url: str) -> str:
    parsed = urlparse(url)
    if not parsed.scheme or not parsed.netloc:
        return ""
    return f"{parsed.scheme.lower()}://{parsed.netloc.lower()}"


class EmbeddedWorkspaceScreensRouter:
    """Decide-once single-origin internal router for Review, Teleprompter, and Progress."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy = load_embedded_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._canonical_origin = _normalize_origin(self.policy["canonical_workspace_origin"])
        self._required_screens: dict[str, dict[str, Any]] = self.policy["embedded_screens"]
        self._mounts: dict[str, dict[str, Any]] = {}
        self._digest: str = ""
        # Pre-compile default internal mounts from policy
        default_mounts = [
            {
                "screen_id": sid,
                "target_url": f"{self._canonical_origin}{cfg['internal_path']}",
                "mount_mode": cfg["mount_mode"],
                "uses_shared_session": True,
                "opens_new_tab": False,
            }
            for sid, cfg in self._required_screens.items()
        ]
        self.compile_mounts(default_mounts)

    @property
    def digest(self) -> str:
        return self._digest

    def compile_mounts(self, mounts: list[dict[str, Any]]) -> dict[str, Any]:
        """Validate every screen mount stays inside canonical workspace origin (decide-once)."""
        compiled: dict[str, dict[str, Any]] = {}
        for m in mounts:
            sid = str(m.get("screen_id") or "").strip()
            target_url = str(m.get("target_url") or "").strip()
            mount_mode = str(m.get("mount_mode") or "in_workspace_panel").strip()
            uses_shared_session = bool(m.get("uses_shared_session", False))
            opens_new_tab = bool(m.get("opens_new_tab", False))

            if target_url.startswith("/"):
                origin = self._canonical_origin
                path = target_url
            else:
                origin = _normalize_origin(target_url)
                path = urlparse(target_url).path or "/"

            if origin != self._canonical_origin or opens_new_tab:
                code = (
                    "cross_origin_iframe_forbidden"
                    if mount_mode == "iframe" and origin != self._canonical_origin
                    else "external_site_forbidden"
                )
                raise EmbeddedScreenError(
                    self._reasons[code],
                    code=code,
                    details={
                        "screen_id": sid,
                        "expected_origin": self._canonical_origin,
                        "actual_origin": origin,
                        "opens_new_tab": opens_new_tab,
                    },
                )
            if self.policy.get("require_shared_session_cookie", True) and not uses_shared_session:
                raise EmbeddedScreenError(
                    self._reasons["separate_session_forbidden"],
                    code="separate_session_forbidden",
                    details={"screen_id": sid},
                )
            compiled[sid] = {
                "screen_id": sid,
                "origin": origin,
                "internal_path": path,
                "full_url": f"{origin}{path}",
                "mount_mode": mount_mode,
                "same_origin": True,
                "uses_shared_session": True,
            }

        missing = [sid for sid in self._required_screens if sid not in compiled]
        if missing:
            raise EmbeddedScreenError(
                self._reasons["missing_embedded_screen"],
                code="missing_embedded_screen",
                details={"missing_screens": missing},
            )

        raw = json.dumps(compiled, sort_keys=True, separators=(",", ":")).encode("utf-8")
        self._digest = hashlib.sha256(raw).hexdigest()
        self._mounts = compiled
        return {"ok": True, "screen_count": len(compiled), "digest": self._digest}

    def resolve_screen(self, screen_id: str) -> dict[str, Any]:
        """Resolve an internal workspace screen mount in O(1)."""
        mount = self._mounts.get(screen_id)
        if mount is None:
            raise EmbeddedScreenError(
                self._reasons["unknown_screen"],
                code="unknown_screen",
                details={"screen_id": screen_id},
            )
        return mount
