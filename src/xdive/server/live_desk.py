"""Thin glue loading canonical Live Desk ring buffer & nuance gate from tools/talk-to-my-ais-by-voice."""

from __future__ import annotations

import importlib
import sys

from .._budag import ensure_voice_turn

ensure_voice_turn()
_mod = importlib.import_module("voice_turn.server.live_desk")
sys.modules[__name__] = _mod
