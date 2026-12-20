"""V46-tl500: Live recipe-driven timeline playback engine (no exported/540p previews).

Streams edits live straight from the timeline recipe head and byte-range source spans.
Refuses exported preview renders and 540p proxy transcodes fail-closed, enforces
fast-forward recipe versioning, and resolves exact frame playback plans in sub-1 ms.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "live-edit-playback-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class LivePlaybackViolationError(ValueError):
    """Raised fail-closed when a caller attempts an exported/540p preview or invalid edit."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_live_playback_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class LiveEditPlaybackEngine:
    """Maintains one fast-forward timeline head and resolves live frame plans with zero preview exports."""

    def __init__(
        self,
        piece_id: str,
        *,
        fps: float | None = None,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_live_playback_policy(policy_path)
        self.piece_id = str(piece_id).strip()
        self.fps = float(fps if fps is not None else self.policy["default_fps"])
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._forbidden_modes = frozenset(self.policy["forbidden_preview_modes"])
        self._allowed_modes = frozenset(self.policy["allowed_playback_modes"])
        self._allowed_actors = frozenset(self.policy["allowed_actor_kinds"])
        self._max_layers = int(self.policy["max_live_layers"])

        self._head_version: int = 0
        self._clips: dict[str, dict[str, Any]] = {}
        # Decide-once sorted interval table rebuilt only when the recipe head changes.
        self._sorted_spans: list[tuple[float, float, int, str]] = []
        self._history: list[dict[str, Any]] = []
        self._head_digest: str = self._compute_head_digest()

    @property
    def head_version(self) -> int:
        return self._head_version

    @property
    def head_digest(self) -> str:
        return self._head_digest

    @property
    def total_duration_sec(self) -> float:
        if not self._sorted_spans:
            return 0.0
        return max(end for _, end, _, _ in self._sorted_spans)

    def _compute_head_digest(self) -> str:
        canonical = json.dumps(
            {
                "piece_id": self.piece_id,
                "head_version": self._head_version,
                "clips": [self._clips[k] for k in sorted(self._clips)],
            },
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")
        return hashlib.sha256(canonical).hexdigest()

    def _rebuild_span_index(self) -> None:
        spans: list[tuple[float, float, int, str]] = []
        for cid, clip in self._clips.items():
            spans.append(
                (
                    float(clip["timeline_start_sec"]),
                    float(clip["timeline_end_sec"]),
                    int(clip["layer"]),
                    cid,
                )
            )
        spans.sort(key=lambda item: (item[0], item[2], item[3]))
        self._sorted_spans = spans
        self._head_digest = self._compute_head_digest()

    def _validate_actor(self, actor: dict[str, Any] | None) -> dict[str, str]:
        row = actor or {"actor_id": "actor:default", "actor_kind": "person"}
        kind = str(row.get("actor_kind") or "").strip().casefold()
        if kind not in self._allowed_actors:
            raise LivePlaybackViolationError(
                self._reasons["invalid_actor_kind"],
                code="invalid_actor_kind",
                details={"actor_kind": kind},
            )
        return {"actor_id": str(row.get("actor_id") or "actor:unknown"), "actor_kind": kind}

    def apply_live_edit(
        self,
        *,
        parent_version: int,
        operation: str,
        clip: dict[str, Any],
        actor: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        """Apply a fast-forward recipe operation and immediately update the live playback index."""
        made_by = self._validate_actor(actor)
        if self.policy.get("require_fast_forward_parent", True) and parent_version != self._head_version:
            raise LivePlaybackViolationError(
                self._reasons["non_fast_forward_edit"],
                code="non_fast_forward_edit",
                details={"parent_version": parent_version, "head_version": self._head_version},
            )

        op = str(operation).strip().casefold()
        clip_id = str(clip.get("clip_id") or "").strip()
        if op == "remove":
            self._clips.pop(clip_id, None)
        else:
            if clip.get("exported_preview_path") or clip.get("proxy_540p_path"):
                code = "proxy_540p_blocked" if clip.get("proxy_540p_path") else "exported_preview_blocked"
                raise LivePlaybackViolationError(
                    self._reasons[code],
                    code=code,
                    details={"clip_id": clip_id},
                )
            byte_range = clip.get("byte_range")
            if self.policy.get("require_byte_range_source", True):
                if (
                    not isinstance(byte_range, dict)
                    or int(byte_range.get("end_byte", -1)) <= int(byte_range.get("start_byte", 0))
                ):
                    raise LivePlaybackViolationError(
                        self._reasons["missing_byte_range"],
                        code="missing_byte_range",
                        details={"clip_id": clip_id},
                    )
            if self.policy.get("require_provenance_or_original", True):
                if not (clip.get("original_content_hash") or clip.get("made_from_ref")):
                    raise LivePlaybackViolationError(
                        self._reasons["missing_provenance"],
                        code="missing_provenance",
                        details={"clip_id": clip_id},
                    )
            stored = {
                "clip_id": clip_id,
                "source_file_id": str(clip["source_file_id"]),
                "original_content_hash": str(clip.get("original_content_hash") or ""),
                "made_from_ref": str(clip.get("made_from_ref") or ""),
                "byte_range": {
                    "start_byte": int(byte_range["start_byte"]),
                    "end_byte": int(byte_range["end_byte"]),
                },
                "source_in_sec": float(clip.get("source_in_sec", 0.0)),
                "timeline_start_sec": float(clip["timeline_start_sec"]),
                "timeline_end_sec": float(clip["timeline_end_sec"]),
                "layer": int(clip.get("layer", 0)),
                "effects": list(clip.get("effects", ())),
            }
            self._clips[clip_id] = stored

        self._head_version += 1
        self._rebuild_span_index()
        entry = {
            "version": self._head_version,
            "parent_version": parent_version,
            "operation": op,
            "clip_id": clip_id,
            "made_by": made_by,
            "head_digest": self._head_digest,
        }
        self._history.append(entry)
        return entry

    def assert_playback_request_allowed(
        self,
        *,
        playback_mode: str = "live_recipe_stream",
        export_preview: bool = False,
        proxy_height_px: int | None = None,
    ) -> None:
        """Fail closed on any attempt to export a preview or render a 540p proxy."""
        mode = str(playback_mode).strip().casefold()
        if export_preview or mode == "exported_preview":
            raise LivePlaybackViolationError(
                self._reasons["exported_preview_blocked"],
                code="exported_preview_blocked",
                details={"playback_mode": mode, "export_preview": export_preview},
            )
        if mode == "proxy_540p" or (
            proxy_height_px is not None
            and not self.policy.get("allow_540p_proxy_render", False)
            and proxy_height_px <= int(self.policy.get("max_proxy_height_px_blocked", 540))
        ):
            raise LivePlaybackViolationError(
                self._reasons["proxy_540p_blocked"],
                code="proxy_540p_blocked",
                details={"playback_mode": mode, "proxy_height_px": proxy_height_px},
            )
        if mode in self._forbidden_modes or mode not in self._allowed_modes:
            raise LivePlaybackViolationError(
                self._reasons["invalid_playback_mode"],
                code="invalid_playback_mode",
                details={"playback_mode": mode},
            )

    def resolve_live_frame(
        self,
        playhead_sec: float,
        *,
        playback_mode: str = "live_recipe_stream",
        export_preview: bool = False,
        proxy_height_px: int | None = None,
    ) -> dict[str, Any]:
        """Compute exact live byte-range clip reads for the given playhead with zero export/transcode."""
        self.assert_playback_request_allowed(
            playback_mode=playback_mode,
            export_preview=export_preview,
            proxy_height_px=proxy_height_px,
        )
        t = float(playhead_sec)
        if t < 0.0:
            raise LivePlaybackViolationError(
                self._reasons["playhead_out_of_bounds"],
                code="playhead_out_of_bounds",
                details={"playhead_sec": t},
            )

        active_layers: list[dict[str, Any]] = []
        for start_sec, end_sec, layer, cid in self._sorted_spans:
            if start_sec > t:
                break
            if end_sec > t:
                c = self._clips[cid]
                active_layers.append(
                    {
                        "clip_id": cid,
                        "layer": layer,
                        "source_file_id": c["source_file_id"],
                        "source_time_sec": round(c["source_in_sec"] + (t - start_sec), 6),
                        "byte_range": c["byte_range"],
                        "effects": c["effects"],
                    }
                )
        if len(active_layers) > self._max_layers:
            raise LivePlaybackViolationError(
                self._reasons["layer_limit_exceeded"],
                code="layer_limit_exceeded",
                details={"active_layer_count": len(active_layers), "max_live_layers": self._max_layers},
            )

        return {
            "piece_id": self.piece_id,
            "head_version": self._head_version,
            "head_digest": self._head_digest,
            "playback_mode": playback_mode,
            "exported_preview_used": False,
            "proxy_540p_used": False,
            "playhead_sec": t,
            "frame_index": int(round(t * self.fps)),
            "active_layers": active_layers,
        }
