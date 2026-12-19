"""One line from the person goes to every actor it names, all at once (V23).

Generic fan-out dispatcher. Each named actor is reached by its own route row: a command that reads the line on standard input
and prints the answer on standard output (the shape of the talk tool, tool:talk-to-my-ais-by-voice). Every actor's run
writes its own row the moment it ends, with the milliseconds it took. A hand-out gives one task to each live actor and
writes one task row per actor. A stop row ends every run in flight for one chat, so all of a chat's helpers stop.

The fan-out, its rows and its routes are a capability of the talk tool; this module only calls it. The intended
registry home is named in the pull request body. The actor rows come from actor_rows() alone, the one place that says
where they are read (V7.7 replaces that source).
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import re
import shutil
import signal
import time
from collections.abc import Callable
from datetime import datetime
from pathlib import Path

from .. import _runtime
from . import turn_router
from .hearing import name_pattern

WAIT_S = 30.0
WORD = re.compile(r"[^\W_]+")


def _every_pattern() -> re.Pattern[str]:
    cfg = turn_router.load_routing_config()
    patterns = cfg.get("all_actor_patterns") or [
        r"\b(every|all)\b(\s+of)?(\s+the)?\s+(ai|ais|agent|agents|assistant|assistants)\b|\beveryone\b"
    ]
    return turn_router.compiled_union_pattern(patterns, flags=re.IGNORECASE)


def _hand_out_spec() -> tuple[re.Pattern[str], str]:
    cfg = turn_router.load_routing_config()
    spec = cfg.get("hand_out") if isinstance(cfg.get("hand_out"), dict) else {}
    pat = str(spec.get("prefix_pattern") or r"^\s*hand\s+out\s*:\s*(.*)$")
    delim = str(spec.get("delimiter") or "|")
    return turn_router.compiled_union_pattern([pat], flags=re.IGNORECASE | re.DOTALL), delim

Sink = Callable[[dict], dict]

# chat id -> the runs in flight for that chat (all of a chat's helpers share its id), so one stop row can end them.
_in_flight: dict[str, set[asyncio.Task]] = {}


def actor_rows(server_actors: list[dict]) -> list[dict]:
    """The actor rows the fan-out reaches. The only place that says where they come from."""
    return [row for row in server_actors if isinstance(row.get("name"), str) and row["name"].strip()]


def matched(line: str, rows: list[dict]) -> list[dict]:
    """Every actor the line names, in the order each is said. A line that names nobody matches nobody: nothing is guessed."""
    found = []
    for row in rows:
        hit = name_pattern(row["name"]).search(line)
        if hit:
            found.append((hit.start(), row))
    return [row for _, row in sorted(found, key=lambda f: f[0])]


def every(text: str) -> bool:
    """True when the line asks for every AI (DATA: `read-data/turn-routing.json` `all_actor_patterns`)."""
    return _every_pattern().search(text) is not None


def hand_out_tasks(text: str) -> list[str] | None:
    """The tasks of a typed hand-out line, or None when the line is not a hand-out (DATA: `hand_out`)."""
    pat, delim = _hand_out_spec()
    hit = pat.match(text)
    if hit is None:
        return None
    body = hit.group(hit.lastindex) if hit.lastindex else ""
    return [task.strip() for task in body.split(delim) if task.strip()]


def live_routes(rows: list[dict]) -> list[dict]:
    """Each actor row with the route that reaches its chat on this computer. A row that names its own route keeps it.
    Otherwise its route_where (the chat's own id in the environment its session route needs, from actors.json) is
    matched against the wake rules (_runtime.get('wake_module').json). A chat no rule reaches has no route: it is named unreachable, never
    guessed."""
    out = []
    for row in rows:
        if row.get("route") is None and isinstance(row.get("route_where"), dict):
            row = {**row, "route": _runtime.get('wake_module').command(_runtime.get('wake_module').clean_where(row["route_where"]))}
        out.append(row)
    return out


def route_of(row: dict) -> list[str] | None:
    """The program argv that reaches this actor on this computer, or None when it is not on this computer."""
    argv = row.get("route")
    if not isinstance(argv, list) or not argv or not all(isinstance(a, str) for a in argv):
        return None
    program = shutil.which(argv[0])
    return None if program is None else [program, *argv[1:]]


def where(row: dict) -> str:
    """The computer an actor is on, in plain words."""
    return f"The computer {row['computer']}" if row.get("computer") else "The computer that holds this actor"


def file_sink(path: str | Path) -> Sink:
    """Append each row to a JSON-lines file with the time it was written (local time, offset included)."""
    target = Path(path)

    def write(row: dict) -> dict:
        stamped = {**row, "at": datetime.now().astimezone().isoformat(timespec="seconds")}
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open("a", encoding="utf-8") as out:
            out.write(json.dumps(stamped, ensure_ascii=False) + "\n")
        return stamped

    return write


async def _kill_group(proc: asyncio.subprocess.Process) -> None:
    """Kill the route's whole process group (it was started as its own session) and reap it."""
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    await proc.wait()


async def _run_once(row: dict, text: str, wait_s: float, kind: str, sink: Sink) -> dict:
    """One actor's run: its route gets the text on standard input and its standard output is the answer row."""
    base = {"kind": kind, "actor": row["name"], "chat": row.get("chat"), "computer": row.get("computer")}
    began = time.monotonic()

    def done(status: str, words: str) -> dict:
        return sink({**base, "status": status, "words": words, "ms": round((time.monotonic() - began) * 1000)})

    argv = route_of(row)
    if argv is None:
        return done("unreachable", f"{where(row)} cannot be reached from this computer: its route is not here.")
    try:
        # Its own process group, so a route that starts children (a shell and what it runs) is stopped whole.
        proc = await asyncio.create_subprocess_exec(
            *argv,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            start_new_session=True,
        )
    except OSError as error:
        return done("unreachable", f"{where(row)} could not start its route: {error}")
    try:
        out, err = await asyncio.wait_for(proc.communicate(text.encode()), wait_s)
    except TimeoutError:
        await _kill_group(proc)
        return done("no_answer", f"{where(row)} did not answer in {wait_s:g} seconds.")
    except asyncio.CancelledError:
        await _kill_group(proc)
        done("stopped", "Stopped by the person before it answered.")
        raise
    if proc.returncode:
        return done("failed", f"Its route ended with exit {proc.returncode}: {err.decode(errors='replace').strip()[-300:]}")
    return done("answered", out.decode(errors="replace").strip())


async def _track(row: dict, text: str, wait_s: float, kind: str, sink: Sink) -> dict:
    """Run one actor and keep its run listed under its chat until it ends, so a stop row can reach it."""
    chat = row.get("chat")
    me = asyncio.current_task()
    if chat:
        _in_flight.setdefault(chat, set()).add(me)
    try:
        return await _run_once(row, text, wait_s, kind, sink)
    finally:
        if chat:
            _in_flight[chat].discard(me)
            if not _in_flight[chat]:
                del _in_flight[chat]


def fit(line: str, rows: list[dict], settings: dict) -> list[dict]:
    """The actor rows whose work the line fits: a content word of the line (not a stop word, at least `min_chars`
    long; actors.json `fit`) appears in the row's working_on or name. Every such row is a target: any of them may take
    the new job. A line that fits nobody returns [] and the one-listener path takes it."""
    rule = settings["fit"]
    stop = set(rule["stop_words"])
    words = {w for w in WORD.findall(line.lower()) if w not in stop and len(w) >= rule["min_chars"]}
    if not words:
        return []
    return [
        row
        for row in rows
        if words & set(WORD.findall(f"{row.get('working_on') or ''} {row.get('name') or ''}".lower()))
    ]


async def fan_out(line: str, rows: list[dict], sink: Sink, wait_s: float = WAIT_S, targets: list[dict] | None = None) -> list[dict]:
    """Each target (default: the actors the line names) is reached at once; each writes its own answer row. Returns the
    rows written (a run that was stopped writes its row and is left out of the list)."""
    if targets is None:
        targets = matched(line, rows)
    if not targets:
        return []
    results = await asyncio.gather(
        *(_track(row, line, wait_s, "answer", sink) for row in targets), return_exceptions=True
    )
    return [r for r in results if isinstance(r, dict)]


async def hand_out(tasks: list[str], rows: list[dict], sink: Sink, wait_s: float = WAIT_S) -> list[dict]:
    """One task to each live actor, all at once; one task row per actor. The counts must match: a task with no live
    actor, or a live actor with no task, is refused and nothing is handed out."""
    live = [row for row in rows if route_of(row) is not None]
    if len(live) != len(tasks):
        raise ValueError(
            f"{len(tasks)} tasks for {len(live)} live actors: one task per live actor, so nothing was handed out"
        )
    results = await asyncio.gather(
        *(_track(row, text, wait_s, "task", sink) for row, text in zip(live, tasks)), return_exceptions=True
    )
    return [r for r in results if isinstance(r, dict)]


def stop(chat: str, sink: Sink) -> dict:
    """End every run in flight for this chat (all its helpers) and write one stop row."""
    runs = list(_in_flight.get(chat, ()))
    for run in runs:
        run.cancel()
    return sink({"kind": "stop", "chat": chat, "runs_stopped": len(runs)})


def stop_all(sink: Sink) -> list[dict]:
    """End every run in flight, for every chat, with one stop row per chat (the person said stop)."""
    return [stop(chat, sink) for chat in list(_in_flight)]


async def _ask(line: str, rows: list[dict], sink: Sink, wait_s: float, stop_chat: str | None, stop_after: float):
    if stop_chat is not None:
        asyncio.get_running_loop().call_later(stop_after, stop, stop_chat, sink)
    return await fan_out(line, rows, sink, wait_s)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="voice-fan-out", description="One line to every named actor, or one task per live actor.")
    parser.add_argument("--actors", required=True, help="JSON file: the actor rows as one JSON array")
    parser.add_argument("--answers", required=True, help="JSON-lines file each answer, task and stop row is appended to")
    parser.add_argument("--wait", type=float, default=WAIT_S, help="seconds an actor has to answer")
    commands = parser.add_subparsers(dest="command", required=True)
    ask = commands.add_parser("ask", help="send one line to every actor it names")
    ask.add_argument("line")
    ask.add_argument("--stop-chat", help="stop every run of this chat after --stop-after seconds")
    ask.add_argument("--stop-after", type=float, default=1.0)
    hand = commands.add_parser("hand-out", help="one task per live actor, tasks from a JSON file")
    hand.add_argument("tasks_file")
    args = parser.parse_args(argv)

    sink = file_sink(args.answers)
    rows = actor_rows(json.loads(Path(args.actors).read_text(encoding="utf-8")))
    if args.command == "ask":
        written = asyncio.run(_ask(args.line, rows, sink, args.wait, args.stop_chat, args.stop_after))
    else:
        tasks = json.loads(Path(args.tasks_file).read_text(encoding="utf-8"))
        written = asyncio.run(hand_out(tasks, rows, sink, args.wait))
    for row in written:
        print(json.dumps(row, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
