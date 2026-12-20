"""V46-tl575: Media gallery zoom, real thumbnail integrity, and file-type filter controller.

Supports continuous pinch/scale zoom mapped to photo-grid column tiers, rejects
grey-box/placeholder-only tiles fail-closed, and maintains decide-once inverted
postings and facet counts by file type for sub-1 ms gallery queries.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "media-gallery-view-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class MediaGalleryError(ValueError):
    """Raised fail-closed when media gallery zoom, thumbnail, or filter contracts fail."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_gallery_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _compute_digest(items: list[dict[str, Any]]) -> str:
    raw = json.dumps(items, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


class MediaGalleryController:
    """Decide-once photo-style media gallery controller with zoom & real-thumbnail gates."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_gallery_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._zoom_cfg: dict[str, Any] = self.policy["zoom"]
        self._min_scale = float(self._zoom_cfg["min_scale"])
        self._max_scale = float(self._zoom_cfg["max_scale"])
        self._tiers: tuple[dict[str, Any], ...] = tuple(self._zoom_cfg["tiers"])
        self._thumb_cfg: dict[str, Any] = self.policy["thumbnail_rules"]
        self._bad_thumb_states = frozenset(self._thumb_cfg["disallowed_thumbnail_states"])
        self._min_thumb_px = int(self._thumb_cfg["min_thumbnail_px"])
        self._allowed_types = frozenset(self.policy["allowed_file_types"])
        self._default_page_size = int(self.policy["default_page_size"])
        self._max_page_size = int(self.policy["max_page_size"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._zoom_scale: float = float(self._zoom_cfg["default_scale"])
        self._zoom_tier: dict[str, Any] = self._resolve_tier(self._zoom_scale)
        self._items_by_id: dict[str, dict[str, Any]] = {}
        self._ordered_all: tuple[dict[str, Any], ...] = ()
        self._by_type: dict[str, tuple[dict[str, Any], ...]] = {
            t: () for t in self.policy["allowed_file_types"]
        }
        self._type_counts: dict[str, int] = {
            t: 0 for t in self.policy["allowed_file_types"]
        }
        self._digest: str = _compute_digest([])
        self._revision: int = 0

        if self.store_path is not None and self.store_path.exists():
            self.load()

    @property
    def digest(self) -> str:
        return self._digest

    @property
    def item_count(self) -> int:
        return len(self._ordered_all)

    def _resolve_tier(self, scale: float) -> dict[str, Any]:
        for tier in self._tiers:
            if float(tier["min_scale"]) <= scale < float(tier["max_scale"]):
                return tier
        return self._tiers[-1]

    def set_zoom(self, scale: float) -> dict[str, Any]:
        """Set continuous pinch/scale zoom and resolve grid columns/tile size."""
        s = float(scale)
        if s < self._min_scale or s > self._max_scale:
            raise MediaGalleryError(
                self._reasons["invalid_zoom_scale"],
                code="invalid_zoom_scale",
                details={"scale": s, "min_scale": self._min_scale, "max_scale": self._max_scale},
            )
        self._zoom_scale = s
        self._zoom_tier = self._resolve_tier(s)
        return {
            "scale": self._zoom_scale,
            "tier_id": self._zoom_tier["tier_id"],
            "columns": int(self._zoom_tier["columns"]),
            "tile_px": int(self._zoom_tier["tile_px"]),
            "pinch_enabled": bool(self._zoom_cfg["pinch_enabled"]),
        }

    def _validate_item(self, item: dict[str, Any]) -> dict[str, Any]:
        mid = str(item.get("media_id") or "").strip()
        if not mid or mid in self._items_by_id:
            raise MediaGalleryError(
                self._reasons["duplicate_media_id"],
                code="duplicate_media_id",
                details={"media_id": mid},
            )
        ftype = str(item.get("file_type") or "").strip()
        if ftype not in self._allowed_types:
            raise MediaGalleryError(
                self._reasons["unknown_file_type"],
                code="unknown_file_type",
                details={"media_id": mid, "file_type": ftype},
            )
        thumb_state = str(item.get("thumbnail_state") or "ready").strip()
        thumb_uri = str(item.get("thumbnail_uri") or "").strip()
        if (
            self._thumb_cfg.get("forbid_grey_placeholder", True)
            and (thumb_state in self._bad_thumb_states or not thumb_uri)
        ):
            raise MediaGalleryError(
                self._reasons["grey_box_thumbnail_forbidden"],
                code="grey_box_thumbnail_forbidden",
                details={"media_id": mid, "thumbnail_state": thumb_state, "thumbnail_uri": thumb_uri},
            )
        tw = int(item.get("thumbnail_width") or 0)
        th = int(item.get("thumbnail_height") or 0)
        if self._thumb_cfg.get("require_thumbnail_dimensions", True) and (
            tw < self._min_thumb_px or th < self._min_thumb_px
        ):
            raise MediaGalleryError(
                self._reasons["invalid_thumbnail_dimensions"],
                code="invalid_thumbnail_dimensions",
                details={"media_id": mid, "width": tw, "height": th, "min_px": self._min_thumb_px},
            )
        return {
            "media_id": mid,
            "file_type": ftype,
            "captured_at": str(item.get("captured_at") or ""),
            "thumbnail_state": thumb_state,
            "thumbnail_uri": thumb_uri,
            "thumbnail_width": tw,
            "thumbnail_height": th,
            "has_hover_scrub": bool(item.get("has_hover_scrub", ftype == "video")),
        }

    def _rebuild_index(self) -> None:
        ordered = sorted(
            self._items_by_id.values(),
            key=lambda x: (x["captured_at"], x["media_id"]),
            reverse=True,
        )
        self._ordered_all = tuple(ordered)
        buckets: dict[str, list[dict[str, Any]]] = {
            t: [] for t in self.policy["allowed_file_types"]
        }
        for item in ordered:
            buckets[item["file_type"]].append(item)
        self._by_type = {t: tuple(v) for t, v in buckets.items()}
        self._type_counts = {t: len(v) for t, v in buckets.items()}
        self._digest = _compute_digest(ordered)

    def bulk_ingest(self, items: list[dict[str, Any]], *, persist: bool = True) -> int:
        """Validate real thumbnails and pre-index all media items by file type once on write."""
        validated: list[dict[str, Any]] = []
        seen: set[str] = set()
        for item in items:
            norm = self._validate_item(item)
            mid = norm["media_id"]
            if mid in seen:
                raise MediaGalleryError(
                    self._reasons["duplicate_media_id"],
                    code="duplicate_media_id",
                    details={"media_id": mid},
                )
            seen.add(mid)
            validated.append(norm)
        for norm in validated:
            self._items_by_id[norm["media_id"]] = norm
        self._revision += 1
        self._rebuild_index()
        if persist and self.store_path is not None:
            self.save()
        return len(validated)

    def query_gallery(
        self,
        *,
        file_type: str | None = None,
        zoom_scale: float | None = None,
        offset: int = 0,
        limit: int | None = None,
    ) -> dict[str, Any]:
        """Return pre-indexed gallery page, file-type counts, and zoom grid layout in O(1)."""
        if zoom_scale is not None:
            self.set_zoom(zoom_scale)
        page_size = self._default_page_size if limit is None else int(limit)
        if page_size <= 0 or page_size > self._max_page_size or offset < 0:
            raise MediaGalleryError(
                self._reasons["invalid_page_size"],
                code="invalid_page_size",
                details={"offset": offset, "limit": page_size},
            )
        if file_type is None:
            pool = self._ordered_all
        else:
            if file_type not in self._allowed_types:
                raise MediaGalleryError(
                    self._reasons["unknown_file_type"],
                    code="unknown_file_type",
                    details={"file_type": file_type},
                )
            pool = self._by_type[file_type]

        page = pool[offset : offset + page_size]
        return {
            "view_id": self.policy["view_id"],
            "zoom_scale": self._zoom_scale,
            "zoom_tier": self._zoom_tier["tier_id"],
            "columns": int(self._zoom_tier["columns"]),
            "tile_px": int(self._zoom_tier["tile_px"]),
            "file_type_filter": file_type,
            "type_counts": self._type_counts,
            "total": len(pool),
            "items": page,
            "revision": self._revision,
            "digest": self._digest,
        }

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "zoom_scale": self._zoom_scale,
            "revision": self._revision,
            "digest": self._digest,
            "items": list(self._ordered_all),
        }
        raw = json.dumps(payload, indent=2, sort_keys=True) + "\n"
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), prefix=".gallery-", suffix=".tmp")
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
        self._items_by_id = {}
        self._revision = int(data.get("revision", 0))
        self.set_zoom(float(data.get("zoom_scale", self._zoom_cfg["default_scale"])))
        for item in data.get("items", []):
            norm = self._validate_item(item)
            self._items_by_id[norm["media_id"]] = norm
        self._rebuild_index()
