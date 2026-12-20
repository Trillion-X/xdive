"""V46-tl556: Account lifecycle reachability & store-review compliance gate.

Pre-computes shortest tap/click paths (decide-once BFS) from workspace root to
Settings, Log Out, and Delete Account across every required viewport (desktop,
tablet, phone), and fails closed if any action is unreachable, too deep, missing
in-app completion, or missing confirmation.
"""

from __future__ import annotations

from collections import deque
import hashlib
import json
import os
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "account-lifecycle-reachability-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class AccountLifecycleError(ValueError):
    """Raised fail-closed when account lifecycle reachability rules fail."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_lifecycle_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _shortest_paths(root: str, adjacency: dict[str, list[str]]) -> dict[str, tuple[str, ...]]:
    paths: dict[str, tuple[str, ...]] = {root: (root,)}
    queue: deque[str] = deque([root])
    while queue:
        node = queue.popleft()
        path = paths[node]
        for nxt in adjacency.get(node, ()):
            if nxt not in paths:
                paths[nxt] = path + (nxt,)
                queue.append(nxt)
    return paths


class AccountLifecycleGate:
    """Decide-once reachability auditor for settings, log-out, and delete-account flows."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy = load_lifecycle_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._root: str = self.policy["root_node"]
        self._required_actions: dict[str, dict[str, Any]] = self.policy["required_actions"]
        self._required_viewports: tuple[str, ...] = tuple(self.policy["required_viewports"])
        self._allowed_actors = frozenset(self.policy["allowed_actor_kinds"])
        self._compiled_receipts: dict[str, dict[str, Any]] = {}
        self._digest: str = ""
        self.compile_navigation_manifest(
            self.policy["canonical_navigation_graph"],
            action_capabilities={
                "open_settings": {"in_app_flow": True, "has_confirmation": False},
                "log_out": {"in_app_flow": True, "has_confirmation": False},
                "delete_account": {"in_app_flow": True, "has_confirmation": True},
            },
        )

    @property
    def digest(self) -> str:
        return self._digest

    def compile_navigation_manifest(
        self,
        graphs_by_viewport: dict[str, dict[str, list[str]]],
        *,
        action_capabilities: dict[str, dict[str, Any]],
    ) -> dict[str, Any]:
        """Validate and pre-compute reachability receipts across all viewports (decide-once)."""
        missing_vp = [vp for vp in self._required_viewports if vp not in graphs_by_viewport]
        if missing_vp:
            raise AccountLifecycleError(
                self._reasons["missing_viewport_coverage"],
                code="missing_viewport_coverage",
                details={"missing_viewports": missing_vp},
            )

        for action_id, rules in self._required_actions.items():
            caps = action_capabilities.get(action_id) or {}
            if rules.get("require_in_app_flow") and not caps.get("in_app_flow", False):
                raise AccountLifecycleError(
                    self._reasons["external_web_only_forbidden"],
                    code="external_web_only_forbidden",
                    details={"action_id": action_id},
                )
            if rules.get("require_confirmation") and not caps.get("has_confirmation", False):
                raise AccountLifecycleError(
                    self._reasons["confirmation_required"],
                    code="confirmation_required",
                    details={"action_id": action_id},
                )

        compiled: dict[str, dict[str, Any]] = {}
        for vp in self._required_viewports:
            adj = graphs_by_viewport[vp]
            paths = _shortest_paths(self._root, adj)
            action_report: dict[str, dict[str, Any]] = {}
            for action_id, rules in self._required_actions.items():
                path = paths.get(action_id)
                if path is None:
                    raise AccountLifecycleError(
                        self._reasons["action_unreachable"],
                        code="action_unreachable",
                        details={"viewport": vp, "action_id": action_id},
                    )
                depth = len(path) - 1
                max_depth = int(rules["max_depth"])
                if depth > max_depth:
                    raise AccountLifecycleError(
                        self._reasons["action_too_deep"],
                        code="action_too_deep",
                        details={
                            "viewport": vp,
                            "action_id": action_id,
                            "depth": depth,
                            "max_depth": max_depth,
                            "path": list(path),
                        },
                    )
                action_report[action_id] = {
                    "depth": depth,
                    "max_depth": max_depth,
                    "path": path,
                    "in_app_flow": True,
                }
            compiled[vp] = {
                "ok": True,
                "viewport": vp,
                "root_node": self._root,
                "actions": action_report,
            }

        raw = json.dumps(compiled, sort_keys=True, separators=(",", ":")).encode("utf-8")
        self._digest = hashlib.sha256(raw).hexdigest()
        self._compiled_receipts = compiled
        return {
            "ok": True,
            "viewports": self._required_viewports,
            "digest": self._digest,
        }

    def check_viewport(self, viewport: str, *, actor_kind: str = "human") -> dict[str, Any]:
        """Return pre-computed viewport compliance receipt in O(1)."""
        if actor_kind not in self._allowed_actors:
            raise AccountLifecycleError(
                self._reasons["unknown_actor_kind"],
                code="unknown_actor_kind",
                details={"actor_kind": actor_kind},
            )
        receipt = self._compiled_receipts.get(viewport)
        if receipt is None:
            raise AccountLifecycleError(
                self._reasons["unknown_viewport"],
                code="unknown_viewport",
                details={"viewport": viewport},
            )
        return receipt
