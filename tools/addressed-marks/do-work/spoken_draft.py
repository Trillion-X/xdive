"""Spoken-drafting mark stream: incremental voice transcript -> positioned live
text/note marks on the active addressed-marks layer with undo, revise, commit,
interruption-safe partial rollback (`ledger:talk:009`), and circle-a-draft-line
attention binding (`ledger:talk:008`).

Invariants:
- Append-only: every partial update, commit, revise, undo, interrupt, and move
  appends operations to `AddressedMarksStore` (`hide_refs`, `translate_by_ref`,
  new text coordinate sets) without mutating or deleting history.
- Mid-sentence interruption safety: partial/interim transcripts live in a
  staging preview mark; interrupting speech discards only the incomplete
  preview and leaves the committed draft at its exact last complete edit.
- Direct raw text by default (`box: False` unless DATA policy enables it) and
  zero artificial glow (`glow: False`).
- Pure DATA defaults loaded from `../read-data/attention-kinds.json`
  (`spoken_draft_policy`); zero closed enums and zero hardcoded app names.
"""

from __future__ import annotations

import copy
import importlib.util
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Mapping, Sequence

_HERE = Path(__file__).resolve().parent


def _load_sibling(filename: str, mod_name: str) -> Any:
    path = _HERE / filename
    spec = importlib.util.spec_from_file_location(mod_name, path)
    if spec is None or spec.loader is None:
        raise ImportError(f"cannot load sibling module {path}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


_STORE_MOD = _load_sibling("marks_store.py", "addressed_marks_spoken_draft_store")
_ATTN_MOD = _load_sibling("attention_regions.py", "addressed_marks_spoken_draft_attn")

AddressedMarksStore = _STORE_MOD.AddressedMarksStore
AttentionKindRegistry = _ATTN_MOD.AttentionKindRegistry
AttentionRegionLedger = _ATTN_MOD.AttentionRegionLedger


def _now_iso() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def _new_id(prefix: str) -> str:
    return f"{prefix}:{uuid.uuid4().hex[:12]}"


class SpokenDraftStream:
    """Positioned spoken-drafting mark stream backed by `AddressedMarksStore`."""

    def __init__(
        self,
        *,
        store: Any | None = None,
        actor: str = "actor:speaker",
        layer_path: str = "/workspace/draft",
        target: Mapping[str, Any] | str | None = None,
        anchor: tuple[float, float] | None = None,
        policy: Mapping[str, Any] | None = None,
        registry: Any | None = None,
        draft_id: str | None = None,
    ) -> None:
        self.store = store if store is not None else AddressedMarksStore()
        self.registry = registry if registry is not None else AttentionKindRegistry.load_default()
        base_policy = copy.deepcopy(dict(self.registry.spoken_draft_policy or {}))
        if policy:
            base_policy.update(dict(policy))
        self.policy: dict[str, Any] = base_policy

        self.draft_id: str = str(draft_id or _new_id("draft"))
        self.actor: str = str(actor).strip() or "actor:speaker"
        self.layer_path: str = str(layer_path)
        if isinstance(target, str):
            self.target: dict[str, Any] = {"address": target}
        elif isinstance(target, Mapping):
            self.target = copy.deepcopy(dict(target))
        else:
            self.target = {"address": "screen:primary"}

        default_x = float(self.policy.get("default_x", 120.0))
        default_y = float(self.policy.get("default_y", 140.0))
        self.anchor_x: float = float(anchor[0]) if anchor is not None else default_x
        self.anchor_y: float = float(anchor[1]) if anchor is not None else default_y
        self.line_height_px: float = float(self.policy.get("line_height_px", 34.0))
        self.font_family: str = str(self.policy.get("font_family", "system-ui"))
        self.font_size: float = float(self.policy.get("font_size", 24.0))
        self.char_width_ratio: float = float(self.policy.get("char_width_ratio", 0.56))
        self.text_box: bool = bool(self.policy.get("text_box", False))
        self.tool_ref: str = str(self.policy.get("tool_ref", "tool:text"))
        self.style_ref: str = str(self.policy.get("style_ref", "style:ink-contrast"))
        self.partial_style_ref: str = str(self.policy.get("partial_style_ref", "style:primary-line"))

        # Committed lines: each entry is {line_id, text, x, y, ref, operation_id, actor, committed_at}
        self._committed: list[dict[str, Any]] = []
        # Pending incremental partial transcript (staged separately from committed edits)
        self._partial: dict[str, Any] | None = None
        # Snapshot stack of committed states for deterministic undo
        self._history: list[list[dict[str, Any]]] = [[]]
        # Append-only event receipt log
        self._events: list[dict[str, Any]] = []

    def _next_line_position(self, override: tuple[float, float] | None = None) -> tuple[float, float]:
        if override is not None:
            return (float(override[0]), float(override[1]))
        return (self.anchor_x, self.anchor_y + len(self._committed) * self.line_height_px)

    def _append_text_mark(
        self,
        *,
        text: str,
        x: float,
        y: float,
        actor: str,
        style_ref: str,
        hide_refs: Sequence[str] = (),
        time: str | None = None,
    ) -> tuple[dict[str, Any], str]:
        op_id = _new_id("mark:draft")
        ref = f"{op_id}:set:0"
        effects: dict[str, Any] = {}
        if hide_refs:
            effects["hide_refs"] = [str(r) for r in hide_refs if r]
        text_payload = {
            "content": str(text),
            "font_family": self.font_family,
            "font_size": self.font_size,
            "box": self.text_box,
        }
        op = self.store.append_operation(
            {
                "id": op_id,
                "target": copy.deepcopy(self.target),
                "tool_ref": self.tool_ref,
                "style_ref": style_ref,
                "created_at": str(time or _now_iso()),
                "made_by": actor,
                "layer_path": self.layer_path,
                "body": {
                    "text": text_payload,
                    "style": {"glow": False},
                    "coordinate_sets": [
                        {
                            "id": "text:0",
                            "refs": [ref],
                            "closed": False,
                            "points": [{"values": [float(x), float(y)]}],
                            "text": text_payload,
                        }
                    ],
                    "effects": effects,
                },
            }
        )
        return op, ref

    def _hide_refs(self, refs: Sequence[str], *, actor: str, time: str | None = None) -> dict[str, Any] | None:
        clean = [str(r) for r in refs if r]
        if not clean:
            return None
        return self.store.append_operation(
            {
                "id": _new_id("mark:draft-hide"),
                "target": copy.deepcopy(self.target),
                "tool_ref": "tool:erase",
                "created_at": str(time or _now_iso()),
                "made_by": actor,
                "layer_path": self.layer_path,
                "body": {
                    "coordinate_sets": [],
                    "effects": {"hide_refs": clean},
                },
            }
        )

    def feed_partial(
        self,
        transcript: str,
        *,
        segment_id: str | None = None,
        position: tuple[float, float] | None = None,
        actor: str | None = None,
        time: str | None = None,
    ) -> dict[str, Any]:
        """Stage an incremental voice transcript as a live preview mark on the active layer.

        Replaces only the prior preview mark via append-only `hide_refs`; never
        touches or alters committed draft lines.
        """
        text = str(transcript)
        speaker = str(actor or self.actor)
        ts = str(time or _now_iso())

        if position is not None:
            px, py = float(position[0]), float(position[1])
        elif self._partial is not None:
            px, py = float(self._partial["x"]), float(self._partial["y"])
        else:
            px, py = self._next_line_position()

        prior_refs = [self._partial["ref"]] if self._partial is not None and self._partial.get("ref") else []

        if not text.strip():
            if prior_refs:
                self._hide_refs(prior_refs, actor=speaker, time=ts)
            self._partial = None
            ev = {
                "op": "partial_cleared",
                "draft_id": self.draft_id,
                "segment_id": segment_id,
                "time": ts,
            }
            self._events.append(ev)
            return copy.deepcopy(ev)

        op, ref = self._append_text_mark(
            text=text,
            x=px,
            y=py,
            actor=speaker,
            style_ref=self.partial_style_ref,
            hide_refs=prior_refs,
            time=ts,
        )
        seg = str(segment_id or (self._partial.get("segment_id") if self._partial else _new_id("seg")))
        self._partial = {
            "segment_id": seg,
            "text": text,
            "x": px,
            "y": py,
            "ref": ref,
            "operation_id": op["id"],
            "actor": speaker,
            "updated_at": ts,
        }
        ev = {
            "op": "partial",
            "draft_id": self.draft_id,
            "segment_id": seg,
            "text": text,
            "ref": ref,
            "position": {"x": px, "y": py},
            "committed_count": len(self._committed),
            "time": ts,
        }
        self._events.append(ev)
        return copy.deepcopy(ev)

    def commit(
        self,
        *,
        text: str | None = None,
        position: tuple[float, float] | None = None,
        actor: str | None = None,
        time: str | None = None,
    ) -> dict[str, Any]:
        """Commit the staged partial (or explicit text) as an immutable draft line mark."""
        speaker = str(actor or (self._partial["actor"] if self._partial else self.actor))
        ts = str(time or _now_iso())

        final_text = str(text if text is not None else (self._partial["text"] if self._partial else "")).strip()
        if not final_text:
            raise ValueError("cannot commit empty spoken draft segment")

        if position is not None:
            px, py = float(position[0]), float(position[1])
        elif self._partial is not None:
            px, py = float(self._partial["x"]), float(self._partial["y"])
        else:
            px, py = self._next_line_position()

        hide = [self._partial["ref"]] if self._partial is not None and self._partial.get("ref") else []
        op, ref = self._append_text_mark(
            text=final_text,
            x=px,
            y=py,
            actor=speaker,
            style_ref=self.style_ref,
            hide_refs=hide,
            time=ts,
        )
        line_entry = {
            "line_id": _new_id("line"),
            "index": len(self._committed),
            "text": final_text,
            "x": px,
            "y": py,
            "ref": ref,
            "operation_id": op["id"],
            "actor": speaker,
            "committed_at": ts,
        }
        self._committed.append(line_entry)
        self._partial = None
        self._history.append(copy.deepcopy(self._committed))

        ev = {
            "op": "commit",
            "draft_id": self.draft_id,
            "line": copy.deepcopy(line_entry),
            "revision": len(self._history) - 1,
            "time": ts,
        }
        self._events.append(ev)
        return copy.deepcopy(ev)

    def interrupt(
        self,
        *,
        reason: str = "speech_interrupted",
        actor: str | None = None,
        time: str | None = None,
    ) -> dict[str, Any]:
        """Mid-sentence interruption guard (`ledger:talk:009`): discard incomplete partial
        and keep the draft at its exact last complete committed edit."""
        speaker = str(actor or self.actor)
        ts = str(time or _now_iso())
        discarded_text = self._partial["text"] if self._partial is not None else None
        discarded_ref = self._partial["ref"] if self._partial is not None else None
        if discarded_ref:
            self._hide_refs([discarded_ref], actor=speaker, time=ts)
        self._partial = None

        ev = {
            "op": "interrupt",
            "draft_id": self.draft_id,
            "reason": str(reason),
            "discarded_partial": discarded_text,
            "preserved_lines": len(self._committed),
            "preserved_text": self.committed_text(),
            "revision": len(self._history) - 1,
            "time": ts,
        }
        self._events.append(ev)
        return copy.deepcopy(ev)

    rollback_partial = interrupt

    def revise(
        self,
        line_selector: int | str,
        new_text: str,
        *,
        actor: str | None = None,
        reason: str = "revise",
        time: str | None = None,
    ) -> dict[str, Any]:
        """Revise a committed draft line in place (append-only hide + new mark at same position)."""
        idx = self._resolve_line_index(line_selector)
        replacement = str(new_text).strip()
        if not replacement:
            raise ValueError("revised draft text must be non-empty")

        speaker = str(actor or self.actor)
        ts = str(time or _now_iso())
        old_line = self._committed[idx]
        op, new_ref = self._append_text_mark(
            text=replacement,
            x=old_line["x"],
            y=old_line["y"],
            actor=speaker,
            style_ref=self.style_ref,
            hide_refs=[old_line["ref"]],
            time=ts,
        )
        updated_line = {
            "line_id": old_line["line_id"],
            "index": idx,
            "text": replacement,
            "x": old_line["x"],
            "y": old_line["y"],
            "ref": new_ref,
            "operation_id": op["id"],
            "actor": speaker,
            "committed_at": ts,
            "revised_from_ref": old_line["ref"],
        }
        self._committed[idx] = updated_line
        self._history.append(copy.deepcopy(self._committed))

        ev = {
            "op": "revise",
            "draft_id": self.draft_id,
            "index": idx,
            "previous_text": old_line["text"],
            "new_text": replacement,
            "previous_ref": old_line["ref"],
            "new_ref": new_ref,
            "reason": str(reason),
            "revision": len(self._history) - 1,
            "time": ts,
        }
        self._events.append(ev)
        return copy.deepcopy(ev)

    def undo(
        self,
        *,
        actor: str | None = None,
        time: str | None = None,
    ) -> dict[str, Any]:
        """Append-only undo: restores the exact previous committed draft snapshot on the active layer."""
        speaker = str(actor or self.actor)
        ts = str(time or _now_iso())

        # If a partial preview is active, drop it first before undoing committed edits?
        # Keep undo focused on committed edits while clearing stale partial safely.
        hide_targets: list[str] = []
        if self._partial is not None and self._partial.get("ref"):
            hide_targets.append(self._partial["ref"])
            self._partial = None

        if len(self._history) <= 1:
            if hide_targets:
                self._hide_refs(hide_targets, actor=speaker, time=ts)
            ev = {
                "op": "undo",
                "draft_id": self.draft_id,
                "undone": False,
                "reason": "no_prior_revision",
                "revision": 0,
                "preserved_text": self.committed_text(),
                "time": ts,
            }
            self._events.append(ev)
            return copy.deepcopy(ev)

        current_snapshot = self._history.pop()
        prev_snapshot = copy.deepcopy(self._history[-1])

        current_refs = {line["ref"] for line in current_snapshot}
        prev_refs = {line["ref"] for line in prev_snapshot}
        # Hide every currently visible ref not still active in prev_snapshot
        hide_targets.extend(sorted(current_refs - prev_refs))
        if hide_targets:
            self._hide_refs(hide_targets, actor=speaker, time=ts)

        # Re-emit any line from prev_snapshot whose ref had been hidden by a prior revise
        visible_now = {p["ref"] for p in self.materialize()["paths"]}
        restored: list[dict[str, Any]] = []
        for idx, line in enumerate(prev_snapshot):
            entry = copy.deepcopy(line)
            entry["index"] = idx
            if entry["ref"] not in visible_now:
                op, new_ref = self._append_text_mark(
                    text=entry["text"],
                    x=entry["x"],
                    y=entry["y"],
                    actor=speaker,
                    style_ref=self.style_ref,
                    time=ts,
                )
                entry["ref"] = new_ref
                entry["operation_id"] = op["id"]
            restored.append(entry)

        self._committed = restored
        self._history[-1] = copy.deepcopy(restored)

        ev = {
            "op": "undo",
            "draft_id": self.draft_id,
            "undone": True,
            "revision": len(self._history) - 1,
            "preserved_lines": len(self._committed),
            "preserved_text": self.committed_text(),
            "time": ts,
        }
        self._events.append(ev)
        return copy.deepcopy(ev)

    def reposition(
        self,
        dx: float,
        dy: float,
        *,
        actor: str | None = None,
    ) -> dict[str, Any]:
        """Translate all active draft marks via append-only `translate_by_ref`."""
        speaker = str(actor or self.actor)
        dx_f, dy_f = float(dx), float(dy)
        moved_refs: list[str] = []
        for line in self._committed:
            self.store.move_mark(
                line["ref"],
                dx_f,
                dy_f,
                target=copy.deepcopy(self.target),
                made_by=speaker,
                layer_path=self.layer_path,
            )
            line["x"] = round(line["x"] + dx_f, 2)
            line["y"] = round(line["y"] + dy_f, 2)
            moved_refs.append(line["ref"])
        if self._partial is not None:
            self.store.move_mark(
                self._partial["ref"],
                dx_f,
                dy_f,
                target=copy.deepcopy(self.target),
                made_by=speaker,
                layer_path=self.layer_path,
            )
            self._partial["x"] = round(self._partial["x"] + dx_f, 2)
            self._partial["y"] = round(self._partial["y"] + dy_f, 2)
            moved_refs.append(self._partial["ref"])
        self.anchor_x = round(self.anchor_x + dx_f, 2)
        self.anchor_y = round(self.anchor_y + dy_f, 2)
        return {"op": "reposition", "dx": dx_f, "dy": dy_f, "moved_refs": moved_refs}

    def _resolve_line_index(self, selector: int | str) -> int:
        if isinstance(selector, int):
            if selector < 0:
                selector = len(self._committed) + selector
            if 0 <= selector < len(self._committed):
                return selector
            raise IndexError(f"draft line index out of range: {selector}")
        key = str(selector)
        for i, line in enumerate(self._committed):
            if line["line_id"] == key or line["ref"] == key:
                return i
        raise KeyError(f"unknown draft line selector: {selector!r}")

    def committed_lines(self) -> list[dict[str, Any]]:
        return copy.deepcopy(self._committed)

    def committed_text(self) -> str:
        return "\n".join(line["text"] for line in self._committed)

    def pending_partial(self) -> dict[str, Any] | None:
        return copy.deepcopy(self._partial)

    def line_boxes(self) -> list[dict[str, Any]]:
        """Return screen-space bounding boxes for every committed draft line (for OCR/circle anchoring)."""
        out: list[dict[str, Any]] = []
        max_w = float(self.policy.get("max_line_width_px", 760.0))
        for idx, line in enumerate(self._committed):
            est_w = min(max_w, max(24.0, len(line["text"]) * self.font_size * self.char_width_ratio))
            out.append(
                {
                    "line_index": idx,
                    "line_id": line["line_id"],
                    "ref": line["ref"],
                    "text": line["text"],
                    "confidence": 1.0,
                    "box": {
                        "x": round(float(line["x"]), 2),
                        "y": round(float(line["y"]), 2),
                        "width": round(est_w, 2),
                        "height": round(self.line_height_px, 2),
                    },
                }
            )
        return out

    def circle_draft_region(
        self,
        mark: Mapping[str, Any],
        *,
        actor: str | None = None,
        target_actor: str | None = None,
        question: str | None = None,
        surface: Mapping[str, Any] | None = None,
        ledger: Any | None = None,
        time: str | float | None = None,
    ) -> dict[str, Any]:
        """Circle/lasso/underline a line of the draft to emit a canonical attention row (`ledger:talk:008`)."""
        ocr_tokens = self.line_boxes()
        row = _ATTN_MOD.attention_from_mark(
            mark,
            actor=actor or self.actor,
            kind="draft_circle",
            surface=surface,
            target_actor=target_actor,
            binding="circle-to-explain",
            ocr_tokens=ocr_tokens,
            context_anchor={
                "draft_id": self.draft_id,
                "layer_path": self.layer_path,
                "full_draft_line_count": len(self._committed),
            },
            question=question,
            time=time,
            layer_path=self.layer_path,
            registry=self.registry,
        )
        if ledger is not None:
            return ledger.append(row)
        return row

    def materialize(self) -> dict[str, Any]:
        return self.store.materialize(
            target_address=self.target.get("address"),
            layer_path=self.layer_path,
        )

    def events(self) -> list[dict[str, Any]]:
        return copy.deepcopy(self._events)


__all__ = ["SpokenDraftStream"]
