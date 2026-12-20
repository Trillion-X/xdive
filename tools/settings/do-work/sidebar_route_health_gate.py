"""V46-tl594: Sidebar route health & error-elimination gate.

Ensures every sidebar item opens a live session-backed screen handler, blocks
per-tab OAuth flows that cause temporarily_unavailable errors, normalizes empty
collections into clean typed empty_state payloads instead of could-not-load
errors, and caches compiled route health once on write (decide-once).
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "sidebar-route-health-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class SidebarRouteHealthError(ValueError):
    """Raised fail-closed when a sidebar route is dead, runs OAuth, or emits banned errors."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_route_health_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class SidebarRouteHealthGate:
    """Decide-once sidebar route health verifier and clean empty-state responder."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy = load_route_health_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._required_routes: tuple[str, ...] = tuple(self.policy["required_sidebar_routes"])
        self._banned_tokens: tuple[str, ...] = tuple(
            t.casefold() for t in self.policy["banned_user_error_tokens"]
        )
        self._allow_per_tab_oauth = bool(self.policy["allow_per_tab_oauth_flow"])
        self._compiled_routes: dict[str, dict[str, Any]] = {}
        self._digest: str = ""

    @property
    def digest(self) -> str:
        return self._digest

    def register_route_table(self, routes: list[dict[str, Any]]) -> dict[str, Any]:
        """Validate all sidebar routes once on write and compile O(1) dispatch table."""
        by_id: dict[str, dict[str, Any]] = {}
        for row in routes:
            rid = str(row.get("route_id") or "").strip()
            handler = str(row.get("handler_id") or "").strip()
            opens = bool(row.get("opens", False))
            uses_shared_session = bool(row.get("uses_shared_session", False))
            starts_oauth = bool(row.get("starts_oauth_flow", False))
            status_message = str(row.get("status_message") or "")

            if not rid or not handler or not opens:
                raise SidebarRouteHealthError(
                    self._reasons["dead_sidebar_item"],
                    code="dead_sidebar_item",
                    details={"route_id": rid, "handler_id": handler, "opens": opens},
                )
            if (not self._allow_per_tab_oauth and starts_oauth) or (
                self.policy.get("require_shared_session", True) and not uses_shared_session
            ):
                raise SidebarRouteHealthError(
                    self._reasons["per_tab_oauth_forbidden"],
                    code="per_tab_oauth_forbidden",
                    details={"route_id": rid, "starts_oauth_flow": starts_oauth},
                )
            lowered = status_message.casefold()
            for tok in self._banned_tokens:
                if tok in lowered:
                    raise SidebarRouteHealthError(
                        self._reasons["banned_error_surface"],
                        code="banned_error_surface",
                        details={"route_id": rid, "matched_token": tok},
                    )
            by_id[rid] = {
                "route_id": rid,
                "handler_id": handler,
                "opens": True,
                "uses_shared_session": True,
                "empty_state_label": str(row.get("empty_state_label") or f"No items in {rid} yet"),
            }

        missing = [r for r in self._required_routes if r not in by_id]
        if missing:
            raise SidebarRouteHealthError(
                self._reasons["missing_required_route"],
                code="missing_required_route",
                details={"missing_routes": missing},
            )

        raw = json.dumps(by_id, sort_keys=True, separators=(",", ":")).encode("utf-8")
        self._digest = hashlib.sha256(raw).hexdigest()
        self._compiled_routes = by_id
        return {"ok": True, "route_count": len(by_id), "digest": self._digest}

    def open_route(
        self,
        route_id: str,
        *,
        items: list[Any] | None = None,
        upstream_error: str | None = None,
    ) -> dict[str, Any]:
        """Resolve a sidebar click in O(1), rejecting banned error text and cleanly handling empty lists."""
        spec = self._compiled_routes.get(route_id)
        if spec is None:
            raise SidebarRouteHealthError(
                self._reasons["unknown_route"],
                code="unknown_route",
                details={"route_id": route_id},
            )
        if upstream_error:
            lowered = upstream_error.casefold()
            for tok in self._banned_tokens:
                if tok in lowered:
                    raise SidebarRouteHealthError(
                        self._reasons["banned_error_surface"],
                        code="banned_error_surface",
                        details={"route_id": route_id, "matched_token": tok},
                    )
        data = items if items is not None else []
        if len(data) == 0 and self.policy.get("empty_collection_renders_empty_state", True):
            return {
                "ok": True,
                "route_id": route_id,
                "handler_id": spec["handler_id"],
                "state": "empty_state",
                "message": spec["empty_state_label"],
                "item_count": 0,
            }
        return {
            "ok": True,
            "route_id": route_id,
            "handler_id": spec["handler_id"],
            "state": "ready",
            "item_count": len(data),
            "items": data,
        }
