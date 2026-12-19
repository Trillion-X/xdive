"""Thin glue wiring canonical unlimited dynamic seats from tools/give-each-ai-a-name-and-voice.

Reads optional user favorite names from `~/.xdive/seat-names.json` (falling back to unlimited
deterministic phonetic call-names with zero ceiling — never crashes at 6 seats, never pronounces
hex IDs). Includes a read-only one-time migration helper from legacy seat-names.json when present.
"""

from __future__ import annotations

import json
import os
import shutil
import sys
import threading
import urllib.request
from pathlib import Path

from .._budag import load_tool_file

NAMES_PATH = Path(os.path.expanduser("~/.xdive/seat-names.json"))
SEATS_PATH = Path(os.path.expanduser("~/.xdive/seats.json"))
_LEGACY_NAMES_PATH = Path(os.path.expanduser("~/.config/freefall/seat-names.json"))


def _migrate_legacy_names(target: Path) -> None:
    if not target.exists() and _LEGACY_NAMES_PATH.is_file():
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(_LEGACY_NAMES_PATH, target)


def load_names(path: Path = NAMES_PATH) -> list[dict]:
    p = Path(path)
    if p == NAMES_PATH:
        _migrate_legacy_names(p)
    if not p.is_file():
        return []
    data = json.loads(p.read_text(encoding="utf-8"))
    return [
        {"name": str(n["name"]).strip(), "sex": n.get("sex")}
        for n in (data.get("names") or [])
        if isinstance(n, dict) and str(n.get("name", "")).strip()
    ]


def load_voices(base_url: str) -> list[dict]:
    with urllib.request.urlopen(base_url.rstrip("/") + "/audio/voices", timeout=2) as response:
        data = json.load(response)
    return [{"id": v["id"], "sex": v.get("sex")} for v in data.get("voices", []) if not v.get("paid")]


def _seats_program():
    return load_tool_file(
        "give-each-ai-a-name-and-voice",
        "do-work/seats.py",
        module_name="xdive_tool_seats",
    )


def Seats(
    store: Path,
    names: list[dict] | None = None,
    voices: list[dict] | None = None,
    *,
    voice_loader=None,
):
    """Unlimited dynamic seat assigner from `tools/give-each-ai-a-name-and-voice`."""
    return _seats_program().Seats(store, names or [], voices or [], voice_loader=voice_loader)


def from_config(base_url: str, names_path: Path = NAMES_PATH, store: Path = SEATS_PATH):
    """Seats for xdive (works even with empty favorite names via dynamic phonetic grammar).

    Never drops persisted seats from `~/.xdive/seats.json` if `voice-local` is still warming up
    on restart: returns a live `Seats` backed by disk plus a lazy `voice_loader` that populates
    available voices as soon as `voice-local` responds.
    """
    clean_base = str(base_url or "").strip()
    voices: list[dict] = []
    if clean_base:
        try:
            voices = load_voices(clean_base)
        except Exception as exc:
            print(
                f"[xdive] seats: voice list at {clean_base} not ready yet ({exc}); keeping saved seats and retrying lazily",
                file=sys.stderr,
                flush=True,
            )
    elif not Path(store).is_file():
        return None

    loader = (lambda: load_voices(clean_base)) if clean_base else None
    return Seats(store, load_names(names_path), voices, voice_loader=loader)


def greet(base_url: str, name: str, voice: str) -> None:
    """Say '<name> here.' in the seat's voice on a daemon thread."""
    body = json.dumps({"input": f"{name} here.", "voice": voice}).encode()

    def run() -> None:
        request = urllib.request.Request(
            base_url.rstrip("/") + "/audio/say",
            data=body,
            headers={"Content-Type": "application/json"},
        )
        try:
            urllib.request.urlopen(request, timeout=300).read()
        except Exception as exc:
            print(f"[xdive] seat greeting not spoken: {exc}", file=sys.stderr, flush=True)

    threading.Thread(target=run, daemon=True).start()
