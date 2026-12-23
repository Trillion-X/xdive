"""Thin glue loading canonical safety tools into xdive.safety.

- KillSwitch comes from tools/stop-everything-an-ai-is-doing/do-work/kill_switch.py.
- SafetyGate, Verdict, terminal_confirm, and egress allow-listing come from
  tools/check-an-action-before-an-ai-takes-it/do-work/check_an_action/.
- acting.py binds the per-user acting lock path to tools/check-an-action-before-an-ai-takes-it/do-work/one_actor_at_a_time.py.
"""

from __future__ import annotations

import re as _re
import sys
from importlib.util import module_from_spec, spec_from_file_location

from .. import platforms as _platforms
from ..tools_root import root

_KILL_SWITCH = root() / "stop-everything-an-ai-is-doing" / "do-work" / "kill_switch.py"
_spec = spec_from_file_location("xdive_tool_stop_everything", _KILL_SWITCH)
assert _spec is not None and _spec.loader is not None
_tool = module_from_spec(_spec)
_spec.loader.exec_module(_tool)
KillSwitch = _tool.KillSwitch
sys.modules[f"{__name__}.killswitch"] = _tool

_ACTION_DO_WORK = str(root() / "check-an-action-before-an-ai-takes-it" / "do-work")
if _ACTION_DO_WORK not in sys.path:
    sys.path.insert(0, _ACTION_DO_WORK)

import check_an_action as _action_pkg  # noqa: E402

gate = _action_pkg.gate
egress = _action_pkg.egress

# Bind xdive.platforms.resolve_platform so brain_host monkeypatches apply to SafetyGate.
gate.resolve_platform = _platforms.resolve_platform  # type: ignore[assignment]

# Re-export helpers/constants from judge-a-shell-command-before-it-runs on gate for parity tests.
for _sym in dir(gate._shell):
    if not _sym.startswith("__") and not hasattr(gate, _sym):
        setattr(gate, _sym, getattr(gate._shell, _sym))

# Ensure self-launch detection catches `xdive` / `-m xdive` in addition to any legacy CLI names.
for _attr in dir(gate._shell):
    _val = getattr(gate._shell, _attr, None)
    if isinstance(_val, _re.Pattern) and _re.search(r"\(\?:(\w+)\|\1\)", _val.pattern):
        _patched = _re.compile(_re.sub(r"\(\?:(\w+)\|\1\)", r"(?:\1|xdive)", _val.pattern), _val.flags)
        setattr(gate._shell, _attr, _patched)
        setattr(gate, _attr, _patched)

# Preserve exact parity fixture wording for nested xdive agent verdicts in xdive.
_BaseSafetyGate = gate.SafetyGate
_orig_text_rules = _BaseSafetyGate.text_rules


def _xdive_text_rules(self, text: str):
    v = _orig_text_rules(self, text)
    if v is not None and v.reason == "starts another agent with its checks off":
        return gate.Verdict(v.action, "starts another xdive agent with its checks off")
    if v is not None and v.reason == "starts another agent":
        return gate.Verdict(v.action, "starts another xdive agent")
    return v


_BaseSafetyGate.text_rules = _xdive_text_rules  # type: ignore[method-assign]

# Bind xdive's local speech model catalog into canonical egress checks.
_orig_stt_is_local = egress.stt_is_local
_orig_keep_local = egress.keep_local
_orig_keep_unnamed_local = egress.keep_unnamed_local


def _xdive_local_speech(spec: str) -> bool:
    from ..audio import local_speech

    return local_speech.is_local(spec)


def _stt_is_local(spec: str, cfg, **kw) -> bool:
    kw.setdefault("is_local_speech", _xdive_local_speech)
    return _orig_stt_is_local(spec, cfg, **kw)


def _keep_local(cfg, **kw) -> list[str]:
    kw.setdefault("is_local_speech", _xdive_local_speech)
    return _orig_keep_local(cfg, **kw)


def _keep_unnamed_local(cfg, why: str, voice_hint: str = "--stt parakeet:v3", **kw) -> list[str]:
    kw.setdefault("is_local_speech", _xdive_local_speech)
    return _orig_keep_unnamed_local(cfg, why, voice_hint, **kw)


egress.stt_is_local = _stt_is_local  # type: ignore[assignment]
egress.keep_local = _keep_local  # type: ignore[assignment]
egress.keep_unnamed_local = _keep_unnamed_local  # type: ignore[assignment]

sys.modules[f"{__name__}.gate"] = gate
sys.modules[f"{__name__}.egress"] = egress

SafetyGate = gate.SafetyGate
Verdict = gate.Verdict
terminal_confirm = gate.terminal_confirm
terminal = gate.terminal_input

__all__ = ["SafetyGate", "Verdict", "KillSwitch", "terminal_confirm", "terminal", "gate", "egress"]
