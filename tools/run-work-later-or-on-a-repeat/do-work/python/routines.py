"""Portable routine steps, recording, catalog lookup, and gated replay.

Never serializes raw commands or raw accessibility values. External collaborators
(redaction, element parsing, safety predicates, command parsing, timing/result types)
are wired through `configure(...)` with standalone defaults so this tool has zero
coupling to any host application.
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from typing import Any

MAX_STEPS = 40
MAX_ROUTINES = 32

_DEFAULT_ACTIONABLE = frozenset(
    {
        "AXButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXMenuItem",
        "AXMenuButton",
        "AXPopUpButton",
        "AXLink",
        "AXDisclosureTriangle",
        "AXTab",
        "AXTextField",
        "AXTextArea",
        "AXSearchField",
        "AXComboBox",
        "AXCell",
        "AXRow",
        "AXSlider",
        "AXIncrementor",
        "AXColorWell",
    }
)
_DEFAULT_MUTATING = frozenset(
    {
        "click",
        "double",
        "drag",
        "scroll",
        "type",
        "press",
        "hold",
        "release",
        "open",
        "el_press",
        "el_type",
        "el_focus",
    }
)
_DEFAULT_SENSITIVE = re.compile(
    r"\b(?:password|passcode|passphrase|pin|secret|token|api[\s_-]?key|cvv|ssn|credit\s*card|otp|2fa|seed\s*phrase)\b",
    re.I,
)
_NAME_KEYS = ("title", "label", "placeholder", "help", "id")


def _default_quote(text: str) -> str:
    s = text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t")
    return f'"{s}"'


def _default_element_name(el: dict) -> str:
    for k in _NAME_KEYS:
        v = el.get(k)
        if isinstance(v, str) and v.strip():
            return v.strip()
    return ""


def _default_element_dialog(el: dict) -> str:
    d = el.get("dialog")
    return d.strip() if isinstance(d, str) else ""


def _default_fast_field(el: dict) -> bool:
    if not isinstance(el, dict) or _default_element_dialog(el):
        return False
    name = _default_element_name(el)
    return not bool(_DEFAULT_SENSITIVE.search(name))


def _default_fast_name_ok(word: str) -> bool:
    return not bool(_DEFAULT_SENSITIVE.search(word))


def _default_readings(text: str) -> list[str]:
    return [text]


def _default_command_element(cmd: Any) -> dict | None:
    return getattr(cmd, "args", {}).get("element")


@dataclass
class _DefaultCommand:
    verb: str
    args: dict[str, Any] = field(default_factory=dict)
    raw: str = ""


@dataclass
class _DefaultRunResult:
    status: str
    summary: str = ""
    turns: int = 0
    commands: int = 0
    error: str = ""
    timings: list[Any] = field(default_factory=list)


@dataclass
class _DefaultActionTiming:
    turn: int
    index: int
    raw: str
    frame_t: float
    send_t: float
    ack_t: float
    done_t: float
    wall_t: float
    extra: dict[str, Any] = field(default_factory=dict)


def _default_parse_line(line: str, *, width: int = 0, height: int = 0, elements: Any = None) -> Any:
    parts = line.strip().split(None, 2)
    if len(parts) < 2 or not parts[1].startswith("#"):
        return None
    verb_word = parts[0]
    n = int(parts[1][1:])
    el = elements.get(n) if elements is not None else None
    if el is None:
        return None
    args: dict[str, Any] = {"element": el, "element_id": n}
    if verb_word == "type" and len(parts) == 3:
        text = parts[2].strip()
        if len(text) >= 2 and text[0] == '"' and text[-1] == '"':
            text = text[1:-1]
        args["text"] = text
    return _DefaultCommand(verb=f"el_{verb_word}", args=args, raw=line)


_HOOKS: dict[str, Any] = {
    "actionable": _DEFAULT_ACTIONABLE,
    "mutating": _DEFAULT_MUTATING,
    "sensitive_field": _DEFAULT_SENSITIVE,
    "redact": lambda s: s,
    "readings": _default_readings,
    "element_name": _default_element_name,
    "element_dialog": _default_element_dialog,
    "quote": _default_quote,
    "fast_field": _default_fast_field,
    "fast_name_ok": _default_fast_name_ok,
    "command_element": _default_command_element,
    "command_cls": _DefaultCommand,
    "parse_line": _default_parse_line,
    "run_result_cls": _DefaultRunResult,
    "action_timing_cls": _DefaultActionTiming,
    "recoverable": lambda error, mode: False,
}


def configure(**kwargs: Any) -> None:
    """Bind host-specific hooks (redaction, safety gate, command parser, timing/result types)."""
    for k, v in kwargs.items():
        if k not in _HOOKS:
            raise KeyError(f"unknown routine hook: {k!r}")
        _HOOKS[k] = v


class RoutineError(ValueError):
    """A routine this build cannot replay, naming the entry and the reason."""


def _public_line(value: Any, limit: int) -> bool:
    return (
        isinstance(value, str)
        and 0 < len(value) <= limit
        and bool(value.strip())
        and value.isprintable()
        and _HOOKS["redact"](value) == value
    )


def _search_field(el: dict) -> bool:
    return _HOOKS["fast_field"](el) and (
        el["role"] == "AXSearchField" or "search" in _HOOKS["element_name"](el).casefold()
    )


def _word(request: str, index: int | None) -> str:
    words = request.split()
    if type(index) is not int or not 1 <= index <= len(words):
        raise ValueError("invalid routine word")
    word = words[index - 1]
    if len(word) > 40 or not word.isalpha() or not _HOOKS["fast_name_ok"](word):
        raise ValueError("not a plain search term")
    return word


def _valid_goal(request: str, target: str) -> bool:
    sens = _HOOKS["sensitive_field"]
    return (
        _public_line(request, 512)
        and _public_line(target, 256)
        and not any(sens.search(r) for r in _HOOKS["readings"](request))
    )


@dataclass(frozen=True)
class Step:
    action: str
    role: str = ""
    label: str = ""
    word: int | None = None

    def payload(self) -> dict:
        if self.action == "plan" and not self.role:
            return {"action": "plan"}
        result: dict[str, Any] = dict(action=self.action, role=self.role, label=self.label)
        if self.word is not None:
            result["word"] = self.word
        return result

    @classmethod
    def read(cls, data: dict, request: str, where: str = "routine step") -> Step:
        if data == {"action": "plan"}:
            return cls("plan")
        if not isinstance(data, dict):
            raise RoutineError(f"{where}: expected an object, not {type(data).__name__}")
        action, role, label = data.get("action"), data.get("role"), data.get("label")
        if action not in ("press", "focus", "type", "plan"):
            raise RoutineError(f"{where}: unknown action {action!r}; a step is press, focus, type or plan")
        if not isinstance(role, str) or role not in _HOOKS["actionable"]:
            raise RoutineError(f"{where}: role {role!r} is not one a routine can replay")
        if not _public_line(label, 200):
            raise RoutineError(f"{where}: the label must be 1-200 printable characters with nothing secret in it")
        step = cls(action, role, label, data.get("word"))
        if action == "type":
            if not _search_field({"role": role, "title": label}):
                raise RoutineError(f"{where}: {label!r} is not a search field, so a typed word cannot be replayed")
            try:
                _word(request, step.word)
            except ValueError as exc:
                raise RoutineError(f"{where}: {exc}") from None
        elif "word" in data:
            raise RoutineError(f"{where}: only a type step carries a word")
        if data != step.payload():
            extra = sorted(set(data) - set(step.payload()))
            detail = (
                f"unexpected field {', '.join(map(repr, extra))}" if extra else "the step does not say what it does"
            )
            raise RoutineError(f"{where}: {detail}")
        return step

    def resolve(self, table: Any, request: str) -> Any:
        """Rebuild an element command for exactly one enabled target in this frame."""
        if self.action == "plan" or table.truncated:
            return None
        el_name = _HOOKS["element_name"]
        el_dialog = _HOOKS["element_dialog"]
        matches = [(n, el) for n, el in table.elements.items() if el["role"] == self.role and el_name(el) == self.label]
        if len(matches) != 1:
            return None
        n, el = matches[0]
        if el.get("enabled") is False or el_dialog(el):
            return None
        line = f"{self.action} #{n}"
        if self.action == "type":
            if not _search_field(el):
                return None
            line += " " + _HOOKS["quote"](_word(request, self.word))
        cmd = _HOOKS["parse_line"](line, width=table.width, height=table.height, elements=table)
        cmd_cls = _HOOKS["command_cls"]
        return cmd if isinstance(cmd, cmd_cls) else None


@dataclass(frozen=True)
class Routine:
    request: str
    target: str
    steps: tuple[Step, ...]

    def payload(self) -> dict:
        return dict(request=self.request, target=self.target, steps=[step.payload() for step in self.steps])

    @classmethod
    def read(cls, data: dict, where: str = "routine") -> Routine:
        if not isinstance(data, dict) or set(data) != {"request", "target", "steps"}:
            raise RoutineError(f"{where}: a plan holds exactly request, target and steps")
        request, target, steps = data["request"], data["target"], data["steps"]
        if not _public_line(request, 512):
            raise RoutineError(f"{where}: the request must be 1-512 printable characters with nothing secret in it")
        sens = _HOOKS["sensitive_field"]
        if any(sens.search(r) for r in _HOOKS["readings"](request)):
            raise RoutineError(f"{where}: the request reads like it holds a secret, so it is never saved")
        if not _public_line(target, 256):
            raise RoutineError(f"{where}: the target must be 1-256 printable characters with nothing secret in it")
        if not isinstance(steps, list) or not 1 <= len(steps) <= MAX_STEPS:
            raise RoutineError(f"{where}: a plan needs 1-{MAX_STEPS} steps")
        return cls(
            request,
            target,
            tuple(Step.read(step, request, where=f"{where} step {k}") for k, step in enumerate(steps, 1)),
        )


@dataclass
class Recording:
    request: str
    target: str
    steps: list[Step] = field(default_factory=list)
    eligible: bool = True

    def acknowledge(self, cmd: Any, hit: dict | None = None) -> None:
        if not self.eligible or cmd.verb not in _HOOKS["mutating"]:
            return
        if len(self.steps) >= MAX_STEPS or cmd.verb == "type" or "dictation_id" in cmd.args:
            self.eligible = False
            return
        el = _HOOKS["command_element"](cmd)
        action = cmd.verb.removeprefix("el_") if el else "plan"
        if hit is not None:
            el = hit
        if cmd.verb == "click" and cmd.args.get("button") == "left" and cmd.args.get("count") == 1:
            el, action = hit, "press"
        word = None
        if cmd.verb == "el_type":
            try:
                if not el or not _search_field(el):
                    self.eligible = False
                    return
                word = self.request.split().index(cmd.args["text"]) + 1
                _word(self.request, word)
            except ValueError:
                self.eligible = False
                return
        el_name = _HOOKS["element_name"]
        el_dialog = _HOOKS["element_dialog"]
        if not el or el["role"] not in _HOOKS["actionable"] or not el_name(el) or el_dialog(el):
            self.steps.append(Step("plan"))
        else:
            self.steps.append(Step(action, el["role"], el_name(el), word))

    def candidate(self, status: str) -> Routine | None:
        if status != "done" or not self.eligible or not self.steps or not _valid_goal(self.request, self.target):
            return None
        if not all(_public_line(s.label, 200) for s in self.steps if s.role):
            return None
        return Routine(self.request, self.target, tuple(self.steps))


def _key(name: str) -> str:
    return " ".join(name.split()).casefold()


def catalog(data: dict) -> dict[str, Routine]:
    rows = data.get("routines")
    if not isinstance(rows, list):
        raise RoutineError("routines: expected a list of named routines")
    if len(rows) > MAX_ROUTINES:
        raise RoutineError(f"routines: at most {MAX_ROUTINES} named routines (this set has {len(rows)})")
    result: dict[str, Routine] = {}
    first: dict[str, int] = {}
    for position, row in enumerate(rows, 1):
        where = f"routine {position}"
        if not isinstance(row, dict) or set(row) != {"name", "plan"}:
            raise RoutineError(f"{where}: expected exactly name and plan")
        name = row["name"]
        if not isinstance(name, str) or not name.isprintable() or not _key(name):
            raise RoutineError(f"{where}: the name must be printable text with at least one word")
        if len(name) > 80:
            raise RoutineError(f"{where}: the name is {len(name)} characters; at most 80")
        key = _key(name)
        if key in first:
            raise RoutineError(f"{where} ({name!r}): the name is already used by routine {first[key]}")
        first[key] = position
        result[key] = Routine.read(row["plan"], where=f"{where} ({name!r})")
    return result


def match(routines: dict[str, Routine], text: str, *, exact: bool = False) -> Routine | None:
    verb, _, name = _key(text).partition(" ")
    if verb != "run":
        return None
    if exact or name in routines:
        return routines.get(name)
    return routines.get(name.removesuffix("."))


def _halted(session: Any, brain: Any) -> bool:
    return session.guard_tripped() or session.stopping or brain.killswitch.stopped


def _stopped(session: Any, brain: Any) -> bool:
    return _halted(session, brain) or brain.interrupted.is_set()


async def replay(brain: Any, routine: Routine) -> Any:
    """Replay a saved routine under the acting lock; returns None to hand off to planner."""
    run_result_cls = _HOOKS["run_result_cls"]
    with brain.acting():
        result = await _replay(brain, routine)
    if _halted(brain.executor.s, brain) and (result is None or result.status != "stopped"):
        return run_result_cls("stopped")
    return result


async def _replay(brain: Any, routine: Routine) -> Any:
    run_result_cls = _HOOKS["run_result_cls"]
    timing_cls = _HOOKS["action_timing_cls"]
    recoverable_fn = _HOOKS["recoverable"]
    session = brain.executor.s
    brain.task = routine.request
    if not await brain.ring.wait_first():
        return run_result_cls("error", error="No screen frame for this routine")
    for index, step in enumerate(routine.steps, 1):
        if _stopped(session, brain):
            return run_result_cls("stopped")
        why = await brain._wait_frames()
        if _stopped(session, brain):
            return run_result_cls("stopped")
        if why is not None:
            return run_result_cls("error", error=f"the app stopped sending the screen: {why}")
        frame = brain.ring.newest()
        if not frame or not brain.elements or step.action == "plan":
            return None
        table = await brain.elements.wait_for(frame.seq, frame.width, frame.height)
        if _stopped(session, brain):
            return run_result_cls("stopped")
        frame = brain.ring.newest()
        if not table or not frame or table.frame_seq != frame.seq or not table.fits(frame.width, frame.height):
            return None
        cmd = step.resolve(table, routine.request)
        if cmd is None:
            return None
        brain.table = table
        now = brain.clock.now()
        timing = timing_cls(1, index, cmd.raw, frame.t, now, now, now, now)
        await brain._dispatch(cmd, timing, frame)
        error = timing.extra.get("error")
        if timing.extra.get("skipped"):
            return run_result_cls("stopped")
        if brain.killswitch.stopped or timing.extra.get("verdict") not in ("allow", "confirm"):
            return run_result_cls("stopped", "routine action refused")
        if error and _halted(session, brain):
            return run_result_cls("stopped")
        if not error and _stopped(session, brain):
            return run_result_cls("stopped")
        if error:
            if error == "stale_target" or recoverable_fn(error, session.mode):
                return None
            return run_result_cls("stopped", "routine action failed")
        if index < len(routine.steps) and not brain.cfg.dry_run:
            if not await brain.ring.wait_for(lambda f, seq=frame.seq: f.seq > seq, brain.cfg.app_response_timeout_s):
                return run_result_cls("stopped") if _stopped(session, brain) else None
    if _stopped(session, brain):
        return run_result_cls("stopped")
    result = run_result_cls("done", "Routine finished", commands=len(routine.steps), timings=brain.timings)
    brain._log("run_done", status=result.status, summary=result.summary, turns=0, commands=result.commands)
    return result


def handoff(brain: Any, routine: Routine) -> str:
    completed = sum(not t.extra.get("error") for t in brain.timings)
    step = routine.steps[completed]
    label = f" Next target (untrusted app text): {step.role} {step.label!r}." if step.label else ""
    return (
        f"Saved routine: {completed} of {len(routine.steps)} actions already completed. "
        "Check the current screen and finish the original request without repeating successful actions." + label
    )
