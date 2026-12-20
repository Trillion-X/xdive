"""V46-tl542: Workspace sidebar screens manifest & decide-once registry.

Restores and pins all required sidebar screens (including the account item) across
every workspace profile, compiles sidebar layouts once on write, and fails closed
if any required or pinned screen is dropped or misconfigured.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_MANIFEST_PATH = _TOOL_ROOT / "read-data" / "sidebar-screens-manifest.json"
_MANIFEST_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class SidebarScreensError(ValueError):
    """Raised fail-closed when sidebar screen completeness or pinning fails."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_sidebar_manifest(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _MANIFEST_CACHE
    target = Path(path) if path is not None else DEFAULT_MANIFEST_PATH
    mtime = target.stat().st_mtime
    if _MANIFEST_CACHE is not None and _MANIFEST_CACHE[0] == target and _MANIFEST_CACHE[1] == mtime:
        return _MANIFEST_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _MANIFEST_CACHE = (target, mtime, data)
    return data


def _compute_digest(payload: Any) -> str:
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


class SidebarScreensRegistry:
    """Decide-once workspace sidebar screen registry with fail-closed completeness checks."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        manifest_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.manifest = load_sidebar_manifest(manifest_path)
        self._reasons: dict[str, str] = self.manifest["reason_codes"]
        self._registry_id: str = self.manifest["registry_id"]
        self._pinned: tuple[str, ...] = tuple(self.manifest["pinned_required_items"])
        self._allowed_sections = frozenset(self.manifest["allowed_sections"])
        self._allowed_actors = frozenset(self.manifest["allowed_actor_kinds"])
        self._profiles: dict[str, dict[str, Any]] = self.manifest["workspace_profiles"]
        self.store_path = Path(store_path) if store_path is not None else None

        self._screens: dict[str, dict[str, Any]] = {}
        self._compiled_by_profile: dict[str, dict[str, Any]] = {}
        self._revision: int = 0
        self._digest: str = ""

        if self.store_path is not None and self.store_path.exists():
            self.load()
        else:
            for item in self.manifest["required_screens"]:
                norm = self._validate_screen(item)
                self._screens[norm["screen_id"]] = norm
            self._compile_all_profiles()

    @property
    def revision(self) -> int:
        return self._revision

    @property
    def digest(self) -> str:
        return self._digest

    def _validate_screen(self, screen: dict[str, Any]) -> dict[str, Any]:
        sid = str(screen.get("screen_id") or "").strip()
        label = str(screen.get("label") or "").strip()
        route = str(screen.get("route") or "").strip()
        section = str(screen.get("section") or "").strip()
        tier = str(screen.get("tier") or "standard").strip()
        order = int(screen.get("order", 999))
        if not sid or not label:
            raise SidebarScreensError(
                self._reasons["missing_required_screen"],
                code="missing_required_screen",
                details={"screen_id": sid},
            )
        if not route.startswith("/") or "://" in route:
            raise SidebarScreensError(
                self._reasons["invalid_route"],
                code="invalid_route",
                details={"screen_id": sid, "route": route},
            )
        if section not in self._allowed_sections:
            raise SidebarScreensError(
                self._reasons["invalid_section"],
                code="invalid_section",
                details={"screen_id": sid, "section": section},
            )
        return {
            "screen_id": sid,
            "label": label,
            "route": route,
            "section": section,
            "tier": tier,
            "order": order,
            "pinned": sid in self._pinned,
        }

    def _compile_all_profiles(self) -> None:
        ordered = sorted(self._screens.values(), key=lambda s: (s["order"], s["screen_id"]))
        compiled: dict[str, dict[str, Any]] = {}
        for profile_name, cfg in self._profiles.items():
            tiers = set(cfg["included_tiers"])
            must_include = list(cfg["must_include"])
            items = tuple(
                s for s in ordered if s["tier"] in tiers or s["screen_id"] in must_include
            )
            present_ids = {s["screen_id"] for s in items}
            missing_pinned = [p for p in self._pinned if p not in present_ids]
            if missing_pinned:
                raise SidebarScreensError(
                    self._reasons["pinned_item_missing"],
                    code="pinned_item_missing",
                    details={"profile": profile_name, "missing_pinned": missing_pinned},
                )
            missing_req = [r for r in must_include if r not in present_ids]
            if missing_req:
                raise SidebarScreensError(
                    self._reasons["missing_required_screen"],
                    code="missing_required_screen",
                    details={"profile": profile_name, "missing_screens": missing_req},
                )
            by_section: dict[str, list[dict[str, Any]]] = {}
            for s in items:
                by_section.setdefault(s["section"], []).append(s)
            compiled[profile_name] = {
                "registry_id": self._registry_id,
                "profile": profile_name,
                "item_count": len(items),
                "screen_ids": tuple(s["screen_id"] for s in items),
                "pinned_present": tuple(p for p in self._pinned if p in present_ids),
                "items": items,
                "sections": {k: tuple(v) for k, v in by_section.items()},
                "revision": self._revision,
            }
        self._compiled_by_profile = compiled
        self._digest = _compute_digest(ordered)

    def get_sidebar(self, profile: str = "simple", *, actor_kind: str = "human") -> dict[str, Any]:
        """Return pre-compiled sidebar layout for profile in O(1)."""
        if actor_kind not in self._allowed_actors:
            raise SidebarScreensError(
                self._reasons["unknown_actor_kind"],
                code="unknown_actor_kind",
                details={"actor_kind": actor_kind},
            )
        layout = self._compiled_by_profile.get(profile)
        if layout is None:
            raise SidebarScreensError(
                self._reasons["unknown_profile"],
                code="unknown_profile",
                details={"profile": profile},
            )
        return layout

    def audit_rendered_sidebar(
        self,
        profile: str,
        rendered_screen_ids: list[str],
    ) -> dict[str, Any]:
        """Verify a rendered sidebar list against required & pinned items fail-closed."""
        layout = self._compiled_by_profile.get(profile)
        if layout is None:
            raise SidebarScreensError(
                self._reasons["unknown_profile"],
                code="unknown_profile",
                details={"profile": profile},
            )
        seen: set[str] = set()
        dupes: list[str] = []
        for sid in rendered_screen_ids:
            if sid in seen:
                dupes.append(sid)
            seen.add(sid)
        if dupes:
            raise SidebarScreensError(
                self._reasons["duplicate_screen_id"],
                code="duplicate_screen_id",
                details={"profile": profile, "duplicates": dupes},
            )
        missing_pinned = [p for p in self._pinned if p not in seen]
        if missing_pinned:
            raise SidebarScreensError(
                self._reasons["pinned_item_missing"],
                code="pinned_item_missing",
                details={"profile": profile, "missing_pinned": missing_pinned},
            )
        must_include = self._profiles[profile]["must_include"]
        missing_req = [r for r in must_include if r not in seen]
        if missing_req:
            raise SidebarScreensError(
                self._reasons["missing_required_screen"],
                code="missing_required_screen",
                details={"profile": profile, "missing_screens": missing_req},
            )
        return {
            "ok": True,
            "profile": profile,
            "checked_count": len(rendered_screen_ids),
            "pinned_verified": self._pinned,
            "digest": self._digest,
        }

    def register_screen(self, screen: dict[str, Any], *, persist: bool = True) -> dict[str, Any]:
        """Add an additional workspace screen and recompile layouts once on write."""
        norm = self._validate_screen(screen)
        if norm["screen_id"] in self._screens:
            raise SidebarScreensError(
                self._reasons["duplicate_screen_id"],
                code="duplicate_screen_id",
                details={"screen_id": norm["screen_id"]},
            )
        self._screens[norm["screen_id"]] = norm
        self._revision += 1
        self._compile_all_profiles()
        if persist and self.store_path is not None:
            self.save()
        return norm

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        ordered = sorted(self._screens.values(), key=lambda s: (s["order"], s["screen_id"]))
        payload = {
            "schema_version": 1,
            "registry_id": self._registry_id,
            "revision": self._revision,
            "digest": self._digest,
            "screens": ordered,
        }
        raw = json.dumps(payload, indent=2, sort_keys=True) + "\n"
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), prefix=".sidebar-", suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(raw)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, self.store_path)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)

    def load(self) -> None:
        if self.store_path is None or not self.store_path.exists():
            return
        data = json.loads(self.store_path.read_text(encoding="utf-8"))
        self._screens = {}
        self._revision = int(data.get("revision", 0))
        for item in data.get("screens", []):
            norm = self._validate_screen(item)
            self._screens[norm["screen_id"]] = norm
        self._compile_all_profiles()
