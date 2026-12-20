"""V46-tl616: Per-actor, per-surface open-DATA screen-row registry.

Replaces hardcoded per-user screen lists across phone, watch, desktop, and web surfaces
with actor-owned rows resolved in O(1) via decide-once precomputed surface tables.
Every actor (person, AI, script, service) uses the exact same row model.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "actor-surface-screens-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class ActorScreenRegistryError(ValueError):
    """Raised fail-closed when a surface, actor, or screen row violates open policy data."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_actor_screen_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class ActorScreenRegistry:
    """Stores per-actor, per-surface screen rows with decide-once compiled read tables."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy = load_actor_screen_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._surfaces: dict[str, dict[str, Any]] = self.policy["surface_classes"]
        self._allowed_actors = frozenset(self.policy["allowed_actor_kinds"])
        self._required_fields = tuple(self.policy["required_screen_row_fields"])

        # (actor_id, surface_class) -> validated ordered list of screen rows
        self._actor_rows: dict[tuple[str, str], list[dict[str, Any]]] = {}
        # Decide-once compiled read cache: (actor_id, surface_class) -> resolved payload
        self._compiled: dict[tuple[str, str], dict[str, Any]] = {}

    def _validate_actor_and_surface(self, actor_id: str, actor_kind: str, surface_class: str) -> tuple[str, str, str]:
        aid = str(actor_id or "").strip()
        if not aid:
            raise ActorScreenRegistryError(
                self._reasons["missing_actor_id"],
                code="missing_actor_id",
            )
        akind = str(actor_kind or "").strip().casefold()
        if akind not in self._allowed_actors:
            raise ActorScreenRegistryError(
                self._reasons["invalid_actor_kind"],
                code="invalid_actor_kind",
                details={"actor_kind": akind},
            )
        surf = str(surface_class or "").strip().casefold()
        if surf not in self._surfaces:
            raise ActorScreenRegistryError(
                self._reasons["unknown_surface_class"],
                code="unknown_surface_class",
                details={"surface_class": surf},
            )
        return aid, akind, surf

    def _build_starter_rows(self, surface_class: str) -> list[dict[str, Any]]:
        starter_ids = self._surfaces[surface_class]["starter_screen_ids"]
        rows: list[dict[str, Any]] = []
        for idx, sid in enumerate(starter_ids):
            slug = sid.split(":", 1)[-1]
            rows.append(
                {
                    "screen_id": sid,
                    "title": slug.replace("_", " ").title(),
                    "route": f"/thing/{slug}",
                    "visible": True,
                    "order_index": idx,
                    "pinned": idx == 0,
                    "source": "surface_starter",
                }
            )
        return rows

    def _compile(self, actor_id: str, actor_kind: str, surface_class: str, rows: list[dict[str, Any]], *, is_custom: bool) -> dict[str, Any]:
        ordered = sorted(rows, key=lambda r: (int(r["order_index"]), str(r["screen_id"])))
        visible = [r for r in ordered if bool(r["visible"])]
        digest = hashlib.sha256(
            json.dumps(ordered, sort_keys=True, separators=(",", ":")).encode("utf-8")
        ).hexdigest()
        payload = {
            "actor_id": actor_id,
            "actor_kind": actor_kind,
            "surface_class": surface_class,
            "is_actor_custom_rows": is_custom,
            "visible_screens": visible,
            "all_screens": ordered,
            "layout_sha256": digest,
        }
        self._compiled[(actor_id, surface_class)] = payload
        return payload

    def set_actor_screens(
        self,
        *,
        actor_id: str,
        actor_kind: str,
        surface_class: str,
        screens: list[dict[str, Any]],
    ) -> dict[str, Any]:
        """Store actor-owned screen rows for a device surface class and compile the fast read entry."""
        aid, akind, surf = self._validate_actor_and_surface(actor_id, actor_kind, surface_class)
        seen: set[str] = set()
        normalized: list[dict[str, Any]] = []
        visible_count = 0
        for row in screens:
            for req in self._required_fields:
                if req not in row or row[req] is None or (isinstance(row[req], str) and not row[req].strip()):
                    raise ActorScreenRegistryError(
                        self._reasons["missing_screen_fields"],
                        code="missing_screen_fields",
                        details={"missing_field": req},
                    )
            sid = str(row["screen_id"]).strip()
            if sid in seen:
                raise ActorScreenRegistryError(
                    self._reasons["duplicate_screen_id"],
                    code="duplicate_screen_id",
                    details={"screen_id": sid},
                )
            seen.add(sid)
            vis = bool(row["visible"])
            if vis:
                visible_count += 1
            normalized.append(
                {
                    "screen_id": sid,
                    "title": str(row["title"]).strip(),
                    "route": str(row["route"]).strip(),
                    "visible": vis,
                    "order_index": int(row["order_index"]),
                    "pinned": bool(row.get("pinned", False)),
                    "source": "actor_row",
                }
            )

        max_visible = int(self._surfaces[surf]["max_visible_screens"])
        if visible_count > max_visible:
            raise ActorScreenRegistryError(
                self._reasons["screen_limit_exceeded"],
                code="screen_limit_exceeded",
                details={"visible_count": visible_count, "max_visible": max_visible, "surface_class": surf},
            )

        self._actor_rows[(aid, surf)] = normalized
        return self._compile(aid, akind, surf, normalized, is_custom=True)

    def get_screens_for_actor(
        self,
        *,
        actor_id: str,
        actor_kind: str,
        surface_class: str,
    ) -> dict[str, Any]:
        """Resolve an actor's screens for a surface class in O(1) from decide-once cache."""
        aid, akind, surf = self._validate_actor_and_surface(actor_id, actor_kind, surface_class)
        cached = self._compiled.get((aid, surf))
        if cached is not None:
            return cached
        rows = self._actor_rows.get((aid, surf))
        if rows is not None:
            return self._compile(aid, akind, surf, rows, is_custom=True)
        starter = self._build_starter_rows(surf)
        return self._compile(aid, akind, surf, starter, is_custom=False)

    def save_json(self, path: str | os.PathLike[str]) -> None:
        target = Path(path)
        target.parent.mkdir(parents=True, exist_ok=True)
        serialized = [
            {
                "actor_id": aid,
                "surface_class": surf,
                "actor_kind": self._compiled.get((aid, surf), {}).get("actor_kind", "person"),
                "screens": rows,
            }
            for (aid, surf), rows in sorted(self._actor_rows.items())
        ]
        target.write_text(json.dumps({"rows": serialized}, indent=2, sort_keys=True), encoding="utf-8")

    @classmethod
    def load_json(
        cls,
        path: str | os.PathLike[str],
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> "ActorScreenRegistry":
        reg = cls(policy_path=policy_path)
        data = json.loads(Path(path).read_text(encoding="utf-8"))
        for entry in data.get("rows", ()):
            reg.set_actor_screens(
                actor_id=entry["actor_id"],
                actor_kind=entry.get("actor_kind", "person"),
                surface_class=entry["surface_class"],
                screens=entry["screens"],
            )
        return reg
