"""Speaking speed by spoken command: the grammar that turns words into a change of a speed row.

"<seat> speak faster", "everyone slower", "<seat> speak at 2.75x", "the <group> group speak slower" and "put <seat> in the
<group> group" are commands. This module reads the words only. Every word, number and reply is data in
read-data/speech-speed.json (passed in as `data`). The rows are written by the voice server (POST /v1/audio/speed/set);
the speed rule is the server's speedAt. Nothing here reads a file or a path.
"""

from __future__ import annotations

import re
from dataclasses import dataclass

_NUMBER_WITH_X = re.compile(r"(\d+(?:\.\d+)?)\s*(?:x|times)\b")


def words(text: str) -> list[str]:
    """Lower-case words and numbers: "2.75x" and "2.75 times" both read as the number 2.75."""
    spaced = _NUMBER_WITH_X.sub(r" \1 ", text.lower())
    return re.findall(r"\d+(?:\.\d+)?|[a-z]+", spaced)


def _is_number(word: str) -> bool:
    return bool(re.fullmatch(r"\d+(?:\.\d+)?", word))


@dataclass(frozen=True)
class Command:
    kind: str  # "speed" or "join"
    path: str  # the row changed: speech, speech.group.A.B or speech.seat.NAME
    seat: str | None  # the seat's name when the command names one
    group: str | None  # the group's path for a group target, or the group a seat joins
    action: str  # "faster", "slower", "set" or "join"
    value: float | None  # the number of a "set" command


def _action(rest: list[str], d: dict) -> tuple[str, float | None] | None:
    numbers = [float(word) for word in rest if _is_number(word)]
    if numbers:
        return ("set", numbers[0]) if numbers[0] > 0 else None
    faster = [word for word in rest if word in d["faster_words"] and word != "speed"]
    if faster or ("speed" in rest and any(word in d["up_words"] for word in rest)):
        return ("faster", None)
    if any(word in d["slower_words"] for word in rest):
        return ("slower", None)
    return None


def parse(text: str, seat_names: list[str], data: dict) -> Command | None:
    """The speed or join command the words are, or None when they are not one (then the brain hears them)."""
    d = data
    fillers = set(d["fillers"]) | set(d.get("legacy_fillers", ()))
    ws = words(text)
    while ws and ws[0] in fillers:
        ws.pop(0)
    # Fillers ("the", "to", "now") are dropped everywhere after the first word, so "put <seat> in the <group> group" is
    # the group named and not "the <group>".
    ws = ws[:1] + [word for word in ws[1:] if word not in fillers]
    if not ws or len(ws) > 14:
        return None
    by_lower = {name.lower(): name for name in seat_names}
    if ws[0] in d["join_words"] and d["group_word"] in ws:
        return _join(ws, d, by_lower)
    speak = set(d["speak_words"])
    heads = speak | set(d["faster_words"]) | set(d["slower_words"])
    k = next((i for i, word in enumerate(ws) if word in heads), None)
    if k is None:
        return None
    target = [word for word in ws[:k] if word not in fillers]
    rest = ws[k + 1:] if ws[k] in speak else ws[k:]
    action = _action(rest, d)
    if action is None or not target:  # "speak faster" with nobody named is the brain's, not a command
        return None
    name, value = action
    if len(target) == 1 and target[0] in d["everyone_words"]:
        return Command("speed", "speech", None, None, name, value)
    if len(target) >= 2 and target[-1] == d["group_word"]:
        group = "speech.group." + ".".join(target[:-1])
        return Command("speed", group, None, group, name, value)
    if len(target) == 1 and target[0] in by_lower:
        seat = by_lower[target[0]]
        return Command("speed", f"speech.seat.{seat}", seat, None, name, value)
    return None


def _join(ws: list[str], d: dict, by_lower: dict[str, str]) -> Command | None:
    if len(ws) < 4 or ws[1] not in by_lower:
        return None
    rest = ws[2:]
    if rest and rest[0] in ("in", "into", "to"):
        rest = rest[1:]
    if len(rest) < 2 or rest[-1] != d["group_word"]:
        return None
    seat = by_lower[ws[1]]
    group = "speech.group." + ".".join(rest[:-1])
    return Command("join", f"speech.seat.{seat}", seat, group, "join", None)


def body(command: Command) -> dict:
    """The request body for POST /v1/audio/speed/set: the server writes the row and answers with the new speed."""
    if command.kind == "join":
        return {"path": command.path, "op": "join", "group": command.group}
    if command.action == "set":
        return {"path": command.path, "op": "set", "value": command.value}
    return {"path": command.path, "op": command.action}


def reply(command: Command, data: dict, speed: float | None) -> str:
    """The words said back, in plain words (the reply templates are data)."""
    if command.kind == "join":
        return data["reply_join"].format(name=command.seat, group=command.group.split("speech.group.", 1)[1])
    shown = f"{speed:.3f}".rstrip("0").rstrip(".")
    if command.seat:
        return data["reply_seat"].format(name=command.seat, speed=shown)
    if command.group:
        return data["reply_group"].format(group=command.group.split("speech.group.", 1)[1].replace(".", " "), speed=shown)
    return data["reply_everyone"].format(speed=shown)
