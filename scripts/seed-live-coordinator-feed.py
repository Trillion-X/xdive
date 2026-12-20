#!/usr/bin/env python3
"""Auto-activate Neon as Jibran's live Coordinator and seed real L083 proof/decision cards.

Talks strictly to the local xdive-daemon HTTP API (default http://127.0.0.1:8765):
  1. POST /v1/space-layers/lead-mode  -> activates Neon as live Coordinator
  2. POST /api/decisions              -> publishes 3 idempotent, 1-click actionable proof cards
  3. POST /v1/desk/events             -> posts Neon's concise activation summary into the feed
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.request
from typing import Any


DEFAULT_BASE_URL = os.environ.get("XDIVE_DAEMON_URL", "http://127.0.0.1:8765").rstrip("/")


def http_json(base_url: str, path: str, payload: dict[str, Any] | None = None, timeout: float = 5.0) -> dict[str, Any]:
    url = f"{base_url}{path}"
    data = None
    headers = {"Accept": "application/json"}
    method = "GET"
    if payload is not None:
        method = "POST"
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        raw = resp.read().decode("utf-8")
        return json.loads(raw) if raw.strip() else {}


def resolve_neon_actor_id(state: dict[str, Any]) -> str:
    actors = state.get("actors")
    if isinstance(actors, list):
        for actor in actors:
            if not isinstance(actor, dict):
                continue
            for key in ("name", "chosen", "display_name", "id"):
                val = actor.get(key)
                if isinstance(val, str) and "neon" in val.lower():
                    actor_id = actor.get("id")
                    if isinstance(actor_id, str) and actor_id.strip():
                        return actor_id.strip()
        for actor in actors:
            if not isinstance(actor, dict):
                continue
            actor_id = actor.get("id")
            if isinstance(actor_id, str) and actor_id.strip() and not actor_id.startswith("mcp_"):
                return actor_id.strip()
    return "t3-neon-coordinator#neon"


def build_live_decisions(neon_actor_id: str) -> list[dict[str, Any]]:
    return [
        {
            "decision_id": "proof:goxdive-hero-b",
            "title": "goxdive.com Hero B preview",
            "summary": "New hero layout is live on goxdive.com/?hero=b.",
            "made_by": "Neon",
            "worker_id": neon_actor_id,
            "rule_pattern": "proof:goxdive-hero-b",
            "source_refs": [
                {
                    "id": "goxdive-hero-b-live",
                    "label": "goxdive.com/?hero=b",
                    "url": "https://goxdive.com/?hero=b",
                    "kind": "live_proof",
                }
            ],
            "choices": [
                {
                    "id": "approve_hero_b",
                    "label": "Approve Hero B",
                    "kind": "approve",
                    "variant": "primary",
                },
                {
                    "id": "keep_hero_a",
                    "label": "Keep Hero A",
                    "kind": "keep",
                    "variant": "secondary",
                },
                {
                    "id": "open_live",
                    "label": "Open Live",
                    "kind": "open_url",
                    "variant": "ghost",
                    "metadata": {"url": "https://goxdive.com/?hero=b"},
                },
            ],
            "metadata": {"proof_url": "https://goxdive.com/?hero=b", "sort_order": 1},
        },
        {
            "decision_id": "proof:elestio-rollout-ethos-jibran",
            "title": "Ethos & jibranakhtar.com update",
            "summary": "Both sites passed checks and are ready to publish live.",
            "made_by": "Neon",
            "worker_id": neon_actor_id,
            "rule_pattern": "deploy:elestio-ethos-jibran",
            "source_refs": [
                {
                    "id": "jibranakhtar-live",
                    "label": "jibranakhtar.com",
                    "url": "https://jibranakhtar.com",
                    "kind": "rollout",
                }
            ],
            "choices": [
                {
                    "id": "deploy_elestio",
                    "label": "Publish Live",
                    "kind": "deploy",
                    "variant": "primary",
                },
                {
                    "id": "hold",
                    "label": "Hold",
                    "kind": "hold",
                    "variant": "secondary",
                },
            ],
            "metadata": {"sort_order": 2},
        },
        {
            "decision_id": "proof:swarms-86-89-digest",
            "title": "xdive desktop updates in progress",
            "summary": "Menu bar, voice, and desk polish are running in parallel.",
            "made_by": "Neon",
            "worker_id": neon_actor_id,
            "rule_pattern": "swarm:86-89-cadence",
            "choices": [
                {
                    "id": "keep_burning_down",
                    "label": "Keep Going",
                    "kind": "continue",
                    "variant": "primary",
                },
                {
                    "id": "pause",
                    "label": "Pause",
                    "kind": "pause",
                    "variant": "secondary",
                },
            ],
            "metadata": {"sort_order": 3},
        },
    ]


def seed(base_url: str) -> dict[str, Any]:
    health = http_json(base_url, "/health")
    state = http_json(base_url, "/api/state")
    neon_actor_id = resolve_neon_actor_id(state)

    lead_res = http_json(
        base_url,
        "/v1/space-layers/lead-mode",
        {
            "enabled": True,
            "leader_actor_id": neon_actor_id,
        },
    )

    seeded_decisions: list[dict[str, Any]] = []
    for card in build_live_decisions(neon_actor_id):
        res = http_json(base_url, "/api/decisions", card)
        seeded_decisions.append(
            {
                "decision_id": card["decision_id"],
                "ok": bool(res.get("ok", True)),
                "status": (res.get("decision") or {}).get("status", "pending"),
            }
        )

    desk_event = http_json(
        base_url,
        "/v1/desk/events",
        {
            "id": "desk:neon:auto-activated",
            "actor_id": neon_actor_id,
            "actor_name": "Neon",
            "mine": False,
            "modality": "typed",
            "text": "Three items are ready above whenever you want to take a look.",
        },
    )

    verified_decisions = http_json(base_url, "/api/decisions")
    verified_state = http_json(base_url, "/api/state")
    return {
        "ok": True,
        "base_url": base_url,
        "daemon_pid": health.get("pid"),
        "coordinator_actor_id": neon_actor_id,
        "lead_mode": verified_state.get("lead_mode") or lead_res.get("lead_mode"),
        "seeded_decisions": seeded_decisions,
        "total_decisions_live": len(verified_decisions.get("decisions", [])),
        "desk_event_ok": bool(desk_event.get("ok", True)),
        "total_desk_events_live": len(verified_state.get("desk_events", [])),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Auto-activate Neon and seed live L083 Coordinator Desk proofs.")
    parser.add_argument("--url", default=DEFAULT_BASE_URL, help="xdive-daemon base URL (default: http://127.0.0.1:8765)")
    args = parser.parse_args()

    try:
        result = seed(args.url.rstrip("/"))
    except urllib.error.URLError as exc:
        print(json.dumps({"ok": False, "error": f"Could not reach {args.url}: {exc}"}, indent=2), file=sys.stderr)
        return 1
    except Exception as exc:  # noqa: BLE001
        print(json.dumps({"ok": False, "error": str(exc)}, indent=2), file=sys.stderr)
        return 1

    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
