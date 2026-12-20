"""V72-4a: Generic DATA-driven hardware button input-row router.

Pure state machine mapping raw button edge/gesture events (`down`, `up`, or pre-classified
`press`, `double_press`, `long_press`, `hold_start`, `hold_end`) against open input rows in
`read-data/hardware-buttons.json`. Zero device, vendor, or product names appear in code; adding
or changing any physical button is a DATA row edit only.
"""

from __future__ import annotations

import json
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable

DEFAULT_BUTTONS_DATA = Path(__file__).resolve().parents[4] / "read-data" / "hardware-buttons.json"


def load_button_config(path: str | Path | None = None) -> dict[str, Any]:
    target = Path(path) if path is not None else DEFAULT_BUTTONS_DATA
    return json.loads(target.read_text(encoding="utf-8"))


@dataclass(frozen=True)
class ButtonEvent:
    """One raw hardware-button edge or gesture event keyed by generic row_id or signal_code."""

    event_kind: str  # "down" | "up" | "press" | "double_press" | "long_press" | "hold_start" | "hold_end"
    ts_ms: float
    row_id: str | None = None
    signal_code: str | None = None
    transport_class: str | None = None
    actor_id: str = "actor:person"
    extra: dict[str, Any] = field(default_factory=dict)


@dataclass(frozen=True)
class RoutedButtonAction:
    matched: bool
    row_id: str | None
    gesture: str | None
    action: str | None
    target: str | None
    signal_kind: str | None
    debounced: bool = False
    ts_ms: float = 0.0
    elapsed_ms: float = 0.0
    extra: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        return {
            "matched": self.matched,
            "row_id": self.row_id,
            "gesture": self.gesture,
            "action": self.action,
            "target": self.target,
            "signal_kind": self.signal_kind,
            "debounced": self.debounced,
            "ts_ms": self.ts_ms,
            "elapsed_ms": self.elapsed_ms,
            "extra": dict(self.extra),
        }


@dataclass
class _RowRuntimeState:
    is_down: bool = False
    down_ts_ms: float | None = None
    last_edge_ts_ms: float | None = None
    last_press_ts_ms: float | None = None
    hold_started: bool = False


class HardwareButtonRouter:
    """Pure DATA-driven router for hardware-button input rows (zero vendor/device names in code)."""

    def __init__(
        self,
        config: dict[str, Any] | None = None,
        *,
        data_path: str | Path | None = None,
        on_action: Callable[[RoutedButtonAction], Any] | None = None,
    ):
        cfg = config if config is not None else load_button_config(data_path)
        self._defaults = dict(cfg.get("defaults") or {})
        self._on_action = on_action
        self._by_row_id: dict[str, dict[str, Any]] = {}
        self._by_signal_code: dict[str, dict[str, Any]] = {}
        self._states: dict[str, _RowRuntimeState] = {}
        for row in cfg.get("input_rows") or ():
            self.register_row(row)

    def register_row(self, row: dict[str, Any]) -> None:
        if row.get("input_kind") != "hardware_button":
            raise ValueError(f"Expected input_kind='hardware_button', got {row.get('input_kind')!r}")
        rid = str(row.get("row_id") or "").strip()
        if not rid:
            raise ValueError("Hardware button input row requires non-empty row_id")
        clean = dict(row)
        self._by_row_id[rid] = clean
        sig = str(clean.get("signal_code") or "").strip()
        if sig:
            self._by_signal_code[sig] = clean
        self._states.setdefault(rid, _RowRuntimeState())

    def rows(self) -> list[dict[str, Any]]:
        return [dict(r) for r in self._by_row_id.values()]

    def _resolve_row(self, event: ButtonEvent) -> dict[str, Any] | None:
        if event.row_id and event.row_id in self._by_row_id:
            return self._by_row_id[event.row_id]
        if event.signal_code and event.signal_code in self._by_signal_code:
            row = self._by_signal_code[event.signal_code]
            if event.transport_class is None or row.get("transport_class") == event.transport_class:
                return row
        return None

    def _emit(
        self,
        row: dict[str, Any],
        gesture: str,
        ts_ms: float,
        t0: float,
        extra: dict[str, Any],
    ) -> RoutedButtonAction:
        gestures = row.get("gestures") or {}
        spec = gestures.get(gesture)
        if not isinstance(spec, dict):
            return RoutedButtonAction(
                matched=False,
                row_id=row["row_id"],
                gesture=gesture,
                action=None,
                target=None,
                signal_kind=None,
                ts_ms=ts_ms,
                elapsed_ms=(time.perf_counter() - t0) * 1000.0,
                extra=dict(extra),
            )
        out = RoutedButtonAction(
            matched=True,
            row_id=row["row_id"],
            gesture=gesture,
            action=str(spec.get("action") or ""),
            target=str(spec.get("target") or "") or None,
            signal_kind=str(spec.get("signal_kind") or "") or None,
            ts_ms=ts_ms,
            elapsed_ms=(time.perf_counter() - t0) * 1000.0,
            extra={**extra, "transport_class": row.get("transport_class")},
        )
        if self._on_action is not None:
            self._on_action(out)
        return out

    def handle_event(self, event: ButtonEvent) -> RoutedButtonAction:
        t0 = time.perf_counter()
        row = self._resolve_row(event)
        if row is None:
            return RoutedButtonAction(
                matched=False,
                row_id=event.row_id,
                gesture=None,
                action=None,
                target=None,
                signal_kind=None,
                ts_ms=event.ts_ms,
                elapsed_ms=(time.perf_counter() - t0) * 1000.0,
                extra=dict(event.extra),
            )

        rid = row["row_id"]
        st = self._states[rid]
        debounce_ms = float(row.get("debounce_ms", self._defaults.get("debounce_ms", 35.0)))
        dbl_ms = float(row.get("double_press_window_ms", self._defaults.get("double_press_window_ms", 320.0)))
        long_ms = float(row.get("long_press_ms", self._defaults.get("long_press_ms", 550.0)))
        kind = event.event_kind.strip().lower()

        if kind in ("press", "double_press", "long_press", "hold_start", "hold_end"):
            if st.last_edge_ts_ms is not None and 0.0 <= (event.ts_ms - st.last_edge_ts_ms) < debounce_ms:
                return RoutedButtonAction(
                    matched=False,
                    row_id=rid,
                    gesture=kind,
                    action=None,
                    target=None,
                    signal_kind=None,
                    debounced=True,
                    ts_ms=event.ts_ms,
                    elapsed_ms=(time.perf_counter() - t0) * 1000.0,
                )
            st.last_edge_ts_ms = event.ts_ms
            return self._emit(row, kind, event.ts_ms, t0, event.extra)

        if kind == "down":
            if st.last_edge_ts_ms is not None and 0.0 <= (event.ts_ms - st.last_edge_ts_ms) < debounce_ms:
                return RoutedButtonAction(
                    matched=False,
                    row_id=rid,
                    gesture=None,
                    action=None,
                    target=None,
                    signal_kind=None,
                    debounced=True,
                    ts_ms=event.ts_ms,
                    elapsed_ms=(time.perf_counter() - t0) * 1000.0,
                )
            st.is_down = True
            st.down_ts_ms = event.ts_ms
            st.last_edge_ts_ms = event.ts_ms
            if "hold_start" in (row.get("gestures") or {}):
                st.hold_started = True
                return self._emit(row, "hold_start", event.ts_ms, t0, event.extra)
            return RoutedButtonAction(
                matched=False,
                row_id=rid,
                gesture="down",
                action=None,
                target=None,
                signal_kind=None,
                ts_ms=event.ts_ms,
                elapsed_ms=(time.perf_counter() - t0) * 1000.0,
            )

        if kind == "up":
            if not st.is_down or st.down_ts_ms is None:
                return RoutedButtonAction(
                    matched=False,
                    row_id=rid,
                    gesture="up",
                    action=None,
                    target=None,
                    signal_kind=None,
                    ts_ms=event.ts_ms,
                    elapsed_ms=(time.perf_counter() - t0) * 1000.0,
                )
            held_ms = max(0.0, event.ts_ms - st.down_ts_ms)
            was_hold = st.hold_started
            st.is_down = False
            st.down_ts_ms = None
            st.hold_started = False
            st.last_edge_ts_ms = event.ts_ms

            if held_ms >= long_ms:
                st.last_press_ts_ms = None
                if "long_press" in (row.get("gestures") or {}):
                    return self._emit(row, "long_press", event.ts_ms, t0, {**event.extra, "held_ms": held_ms})
                if was_hold and "hold_end" in (row.get("gestures") or {}):
                    return self._emit(row, "hold_end", event.ts_ms, t0, {**event.extra, "held_ms": held_ms})

            if was_hold and "hold_end" in (row.get("gestures") or {}) and held_ms >= debounce_ms * 2:
                st.last_press_ts_ms = None
                return self._emit(row, "hold_end", event.ts_ms, t0, {**event.extra, "held_ms": held_ms})

            if st.last_press_ts_ms is not None and 0.0 < (event.ts_ms - st.last_press_ts_ms) <= dbl_ms:
                st.last_press_ts_ms = None
                if "double_press" in (row.get("gestures") or {}):
                    return self._emit(row, "double_press", event.ts_ms, t0, {**event.extra, "held_ms": held_ms})

            st.last_press_ts_ms = event.ts_ms
            return self._emit(row, "press", event.ts_ms, t0, {**event.extra, "held_ms": held_ms})

        raise ValueError(f"Unknown button event_kind: {event.event_kind!r}")
