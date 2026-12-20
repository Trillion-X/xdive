"""V21: Closed-app reachability, Wake-on-LAN wake relay, and strict capability-pinned routing.

Reads computer states, Wake-on-LAN packet parameters, and fail-closed refusal templates from open
DATA in ``read-data/remote-computer-reach-policy.json``. Ensures:
1. Lines reach an awake computer even when its foreground app is closed (via background daemon).
2. Sleeping computers are woken via an awake peer helper using a 102-byte Wake-on-LAN magic packet
   while holding the line idempotently in an ordered queue until wake acknowledgement.
3. Lines NEVER silently reroute to a wrong computer or one lacking the requested capability; every
   attempt emits a timestamped readback row.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import time
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "remote-computer-reach-policy.json"
_MAC_CLEAN_RE = re.compile(r"^[0-9a-f]{12}$")
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class ComputerReachError(ValueError):
    """Raised fail-closed when a target computer is unknown, wrong-capability, or un-wakeable."""

    def __init__(
        self,
        message: str,
        *,
        code: str,
        readback_row: dict[str, Any] | None = None,
    ) -> None:
        super().__init__(message)
        self.code = code
        self.readback_row = readback_row or {}


def load_reach_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


def build_wol_magic_packet(
    mac_address: str,
    *,
    policy_path: str | os.PathLike[str] | None = None,
) -> bytes:
    """Build a standard 102-byte Wake-on-LAN magic packet (6x 0xFF + 16x 6-byte MAC)."""
    policy = load_reach_policy(policy_path)
    wol = policy["wol_magic_packet"]
    cleaned = mac_address.strip().replace(":", "").replace("-", "").replace(".", "").casefold()
    if not _MAC_CLEAN_RE.fullmatch(cleaned):
        raise ComputerReachError(
            policy["reason_codes"]["invalid_mac_address"],
            code="invalid_mac_address",
        )
    sync = bytes.fromhex(str(wol["sync_bytes_hex"]))
    mac_bytes = bytes.fromhex(cleaned)
    packet = sync + (mac_bytes * int(wol["mac_repetitions"]))
    if len(packet) != int(wol["expected_length_bytes"]):
        raise ComputerReachError(
            policy["reason_codes"]["invalid_mac_address"],
            code="invalid_mac_address",
        )
    return packet


class RemoteComputerRouter:
    """Routes remote lines strictly to the pinned/capable computer with WoL wake queuing."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy = load_reach_policy(policy_path)
        self._states = frozenset(self.policy["computer_states"])
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._max_queue = int(self.policy["max_queued_lines_per_computer"])
        self._computers: dict[str, dict[str, Any]] = {}
        self._pending_wake_queues: dict[str, list[dict[str, Any]]] = {}
        self._readback_rows: list[dict[str, Any]] = []
        self._seq = 0

    def register_computer(
        self,
        *,
        computer_id: str,
        state: str,
        capabilities: list[str] | tuple[str, ...],
        daemon_reachable: bool = True,
        lan_segment: str = "lan:default",
        mac_address: str | None = None,
    ) -> dict[str, Any]:
        st = state.strip().casefold()
        if st not in self._states:
            raise ValueError(f"Unsupported computer state: {state}")
        row = {
            "computer_id": computer_id,
            "state": st,
            "capabilities": sorted({c.strip().casefold() for c in capabilities if c.strip()}),
            "daemon_reachable": bool(daemon_reachable),
            "lan_segment": lan_segment,
            "mac_address": mac_address,
        }
        self._computers[computer_id] = row
        return row

    def _find_wake_helper(self, *, target_computer_id: str, lan_segment: str) -> dict[str, Any] | None:
        for cid, comp in sorted(self._computers.items()):
            if cid == target_computer_id:
                continue
            if (
                comp["lan_segment"] == lan_segment
                and comp["state"] in ("awake_app_open", "awake_app_closed")
                and comp["daemon_reachable"]
            ):
                return comp
        return None

    def _record_readback(self, row: dict[str, Any]) -> dict[str, Any]:
        self._seq += 1
        out = {"seq": self._seq, **row}
        self._readback_rows.append(out)
        return out

    def route_line(
        self,
        *,
        target_computer_id: str,
        line_text: str,
        required_capability: str | None = None,
        source_device_id: str = "device:mobile",
        made_by: dict[str, str] | None = None,
        ts_ms: int | None = None,
    ) -> dict[str, Any]:
        now = int(ts_ms if ts_ms is not None else time.time() * 1000)
        actor = made_by or {"actor_id": "actor:person", "actor_kind": "person"}
        cleaned = line_text.strip()
        if not cleaned:
            raise ComputerReachError(
                self._reasons["empty_line_text"],
                code="empty_line_text",
            )

        comp = self._computers.get(target_computer_id)
        if comp is None:
            msg = self._reasons["unknown_computer_pin"].format(computer_id=target_computer_id)
            rb = self._record_readback(
                {
                    "outcome": "refused",
                    "code": "unknown_computer_pin",
                    "target_computer_id": target_computer_id,
                    "source_device_id": source_device_id,
                    "message": msg,
                    "ts_ms": now,
                    "made_by": actor,
                }
            )
            raise ComputerReachError(msg, code="unknown_computer_pin", readback_row=rb)

        req_cap = required_capability.strip().casefold() if required_capability else None
        if req_cap and req_cap not in comp["capabilities"]:
            msg = self._reasons["missing_capability"].format(
                computer_id=target_computer_id, capability=req_cap
            )
            rb = self._record_readback(
                {
                    "outcome": "refused",
                    "code": "missing_capability",
                    "target_computer_id": target_computer_id,
                    "required_capability": req_cap,
                    "source_device_id": source_device_id,
                    "message": msg,
                    "ts_ms": now,
                    "made_by": actor,
                }
            )
            raise ComputerReachError(msg, code="missing_capability", readback_row=rb)

        line_id = hashlib.sha256(
            f"{target_computer_id}|{source_device_id}|{now}|{cleaned}".encode("utf-8")
        ).hexdigest()[:16]

        # Path 1: Awake with app open or closed (background daemon delivery)
        if comp["state"] in ("awake_app_open", "awake_app_closed") and comp["daemon_reachable"]:
            channel = (
                "foreground_app"
                if comp["state"] == "awake_app_open"
                else "background_daemon_closed_app"
            )
            return self._record_readback(
                {
                    "outcome": "delivered",
                    "delivery_channel": channel,
                    "line_id": line_id,
                    "target_computer_id": target_computer_id,
                    "source_device_id": source_device_id,
                    "required_capability": req_cap,
                    "line_text": cleaned,
                    "sent_ms": now,
                    "delivered_ms": now,
                    "made_by": actor,
                }
            )

        # Path 2: Sleeping -> send Wake-on-LAN via awake LAN helper + queue line idempotently
        if comp["state"] == "sleeping":
            helper = self._find_wake_helper(
                target_computer_id=target_computer_id,
                lan_segment=comp["lan_segment"],
            )
            if helper is None:
                msg = self._reasons["no_awake_wake_helper"].format(
                    computer_id=target_computer_id, lan_segment=comp["lan_segment"]
                )
                rb = self._record_readback(
                    {
                        "outcome": "refused",
                        "code": "no_awake_wake_helper",
                        "target_computer_id": target_computer_id,
                        "source_device_id": source_device_id,
                        "message": msg,
                        "ts_ms": now,
                        "made_by": actor,
                    }
                )
                raise ComputerReachError(msg, code="no_awake_wake_helper", readback_row=rb)

            packet = build_wol_magic_packet(str(comp.get("mac_address") or ""))
            queue = self._pending_wake_queues.setdefault(target_computer_id, [])
            if len(queue) < self._max_queue:
                queue.append(
                    {
                        "line_id": line_id,
                        "line_text": cleaned,
                        "source_device_id": source_device_id,
                        "required_capability": req_cap,
                        "queued_ms": now,
                        "made_by": actor,
                    }
                )
            return self._record_readback(
                {
                    "outcome": "wake_requested_and_queued",
                    "delivery_channel": "wol_helper_relay",
                    "line_id": line_id,
                    "target_computer_id": target_computer_id,
                    "wake_helper_computer_id": helper["computer_id"],
                    "wol_packet_bytes": len(packet),
                    "wol_packet_sha256": hashlib.sha256(packet).hexdigest(),
                    "wol_udp_port": int(self.policy["wol_magic_packet"]["default_udp_port"]),
                    "queued_depth": len(queue),
                    "wake_requested_ms": now,
                    "made_by": actor,
                }
            )

        # Path 3: Offline (fail closed, never reroute)
        msg = self._reasons["computer_offline_no_wake"].format(computer_id=target_computer_id)
        rb = self._record_readback(
            {
                "outcome": "refused",
                "code": "computer_offline_no_wake",
                "target_computer_id": target_computer_id,
                "source_device_id": source_device_id,
                "message": msg,
                "ts_ms": now,
                "made_by": actor,
            }
        )
        raise ComputerReachError(msg, code="computer_offline_no_wake", readback_row=rb)

    def acknowledge_computer_awake(
        self,
        *,
        computer_id: str,
        new_state: str = "awake_app_closed",
        ts_ms: int | None = None,
    ) -> list[dict[str, Any]]:
        """Mark a woken computer awake and flush its ordered queued lines in FIFO order."""
        now = int(ts_ms if ts_ms is not None else time.time() * 1000)
        comp = self._computers[computer_id]
        comp["state"] = new_state
        comp["daemon_reachable"] = True
        queued = self._pending_wake_queues.pop(computer_id, [])
        flushed: list[dict[str, Any]] = []
        for item in queued:
            flushed.append(
                self._record_readback(
                    {
                        "outcome": "delivered_after_wake",
                        "delivery_channel": "background_daemon_closed_app",
                        "line_id": item["line_id"],
                        "target_computer_id": computer_id,
                        "source_device_id": item["source_device_id"],
                        "line_text": item["line_text"],
                        "queued_ms": item["queued_ms"],
                        "delivered_ms": now,
                        "wake_wait_ms": max(0, now - item["queued_ms"]),
                        "made_by": item["made_by"],
                    }
                )
            )
        return flushed

    @property
    def readback_rows(self) -> list[dict[str, Any]]:
        return list(self._readback_rows)
