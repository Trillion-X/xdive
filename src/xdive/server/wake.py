"""Speech never waits for an agent that is not listening: it wakes the agent's chat.

When the person speaks to an agent (by name, or as the conversation they are
in) and that agent is not inside xdive_listen, the brain hands its chat the
words as a new turn with the chat's own command (the route rows of
src/xdive/wake.json name each kind of chat's command). The chat answers
out loud with xdive_act say. xdive speaks
only what an event row reports happened (R147): no filler, no holding line.

Each agent's MCP server reports which chat it belongs to: the values of the
environment variables the routes need (`where_of`), checked to be plain ids.
The command runs without a shell, its words on standard input.
"""

from __future__ import annotations

import asyncio
import json
import os
import re
import shutil
import subprocess
import sys
from importlib.resources import files
from pathlib import Path

from .. import tools_root

# The person's own routes (XDIVE_WAKE_RULES: a file of the same shape) replace the shipped ones.
RULES = json.loads(
    Path(os.environ["XDIVE_WAKE_RULES"]).read_text(encoding="utf-8")
    if os.environ.get("XDIVE_WAKE_RULES")
    else files("xdive").joinpath("wake.json").read_text(encoding="utf-8")
)
# This project's root (src/xdive/server/wake.py is three folders below it): the seeds reader's copy is read from here.
PROJECT_ROOT = Path(__file__).resolve().parents[3]
# A chat id: letters, digits and : . _ @ / - only, so it can only ever be one argument.
SAFE_ID = re.compile(r"^[A-Za-z0-9:._@/-]{1,200}$")
RUN_LIMIT_S = float(RULES.get("run_limit_s", 600))


def needs_keys() -> tuple[str, ...]:
    """Every environment/session key declared by `wake.json` routes (open DATA list, zero hardcoded harnesses)."""
    seen: list[str] = []
    for row in RULES.get("routes", ()):
        for name in row.get("needs", ()):
            if isinstance(name, str) and name and name not in seen:
                seen.append(name)
    return tuple(seen)


def where_of(env=os.environ) -> dict[str, str]:
    """The chat ids this process inherited that some route needs."""
    names = {n for row in RULES["routes"] for n in row["needs"]}
    return {n: env[n] for n in sorted(names) if SAFE_ID.match(env.get(n) or "")}


def clean_where(where) -> dict[str, str]:
    if not isinstance(where, dict):
        return {}
    return {k: v for k, v in where.items() if isinstance(k, str) and isinstance(v, str) and SAFE_ID.match(v)}


def command(where: dict[str, str]) -> list[str] | None:
    """The first route this chat has, filled in and found on this Mac, else None."""
    path = os.pathsep.join([os.environ.get("PATH", ""), *(os.path.expanduser(p) for p in RULES["search_path"])])
    for row in RULES["routes"]:
        if not all(n in where for n in row["needs"]):
            continue
        program = shutil.which(row["run"][0], path=path)
        if program is None:
            continue
        return [program, *(re.sub(r"\{(\w+)\}", lambda m: where[m.group(1)], a) for a in row["run"][1:])]
    return None


def spawn_command(
    project: str | None = None,
    title: str = "Parallel task",
    harness: str | None = None,
) -> list[str] | None:
    """Command to start a fresh parallel agent worker from DATA `spawn_routes` (no single-harness lock-in)."""
    routes = RULES.get("spawn_routes")
    if not isinstance(routes, list) or not routes:
        legacy = RULES.get("spawn")
        routes = [legacy] if isinstance(legacy, dict) else []
    if not routes:
        return None
    wanted = (harness or os.environ.get("XDIVE_SPAWN_HARNESS") or "").strip().lower()
    ordered = [r for r in routes if isinstance(r, dict) and r.get("run")]
    if wanted:
        exact = [r for r in ordered if str(r.get("id") or "").strip().lower() == wanted]
        if not exact:
            return None
        ordered = exact
    path = os.pathsep.join([os.environ.get("PATH", ""), *(os.path.expanduser(p) for p in RULES["search_path"])])
    safe_title = re.sub(r"\s+", " ", (title or "Parallel task").strip())[:80] or "Parallel task"
    for spec in ordered:
        program = shutil.which(spec["run"][0], path=path)
        if program is None:
            continue
        proj = os.environ.get("XDIVE_SPAWN_PROJECT") or project or spec.get("project_default") or str(PROJECT_ROOT)
        vals = {"project": proj, "title": safe_title}
        return [program, *(re.sub(r"\{(\w+)\}", lambda m: vals.get(m.group(1), ""), a) for a in spec["run"][1:])]
    return None


def is_busy(chat: str) -> bool:
    """True while `chat` currently holds its in-flight turn lock."""
    lock = _chats.get(chat)
    return bool(lock is not None and lock.locked())


async def spawn(argv: list[str], words: str) -> tuple[str | None, str | None]:
    """Launch a fresh parallel agent worker via `spawn_command`; returns (session_or_thread_id, error)."""
    try:
        proc = await asyncio.create_subprocess_exec(
            *argv,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
    except OSError as exc:
        return None, type(exc).__name__
    try:
        async with asyncio.timeout(min(RUN_LIMIT_S, 60.0)):
            out, err = await proc.communicate(words.encode())
    except TimeoutError:
        proc.kill()
        await proc.wait()
        return None, "spawn timed out"
    if proc.returncode:
        return None, f"exit {proc.returncode}: {err.decode(errors='replace').strip()[:200]}"
    raw = out.decode(errors="replace").strip()
    thread_id = None
    if raw:
        try:
            parsed = json.loads(raw[raw.find("{"):] if "{" in raw else raw)
            if isinstance(parsed, dict):
                thread_id = (
                    parsed.get("threadId")
                    or parsed.get("thread_id")
                    or parsed.get("session_id")
                    or parsed.get("conversation_id")
                    or parsed.get("id")
                )
            elif isinstance(parsed, str):
                thread_id = parsed
        except ValueError:
            thread_id = raw.splitlines()[-1].strip()
    return (str(thread_id) if thread_id else None), None


def seeds_block(text: str) -> str:
    """The newest shared seeds about the person's words, from the seeds reader (V27); a failure is said, never silent."""
    seeds = RULES["seeds"]
    run = [os.path.expanduser(part) for part in seeds["run"]]
    if run and run[0] == "python3":
        run[0] = sys.executable
    rel = run[-1]
    if os.environ.get("XDIVE_SEEDS_READER"):
        run[-1] = os.environ["XDIVE_SEEDS_READER"]
    else:
        rel_tool = rel[len("tools/"):] if rel.startswith("tools/") else rel
        bundled = tools_root.root() / rel_tool
        run[-1] = str(bundled if bundled.exists() else (PROJECT_ROOT / rel))
    try:
        done = subprocess.run([*run, "brief", text, "--limit", str(seeds["limit"])], capture_output=True, text=True,
                              timeout=seeds["timeout_s"], check=True)
        return json.loads(done.stdout[done.stdout.find("{"):])["block"]
    except (OSError, subprocess.SubprocessError, ValueError, KeyError) as exc:
        return f"The shared seeds could not be read just now ({type(exc).__name__}). Say that in your reply before you act."


def message(heard: dict, name: str) -> str:
    return RULES["message"].format(text=heard["text"], heard_at=heard["heard_at"], name=name, seeds=seeds_block(heard["text"]))


# One writer per chat (V7.3): a chat takes one turn at a time. Words that come while its turn runs wait in
# _pending[chat] and go in as its next turn, in the order they were said. A run that does not end in RUN_LIMIT_S
# is stopped and reported as a failure; it is never counted as "taken" (the old timeout returned None).
_chats: dict[str, asyncio.Lock] = {}
_pending: dict[str, list[str]] = {}


async def _once(argv: list[str], words: str) -> str | None:
    try:
        proc = await asyncio.create_subprocess_exec(
            *argv,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.DEVNULL,
            stderr=asyncio.subprocess.PIPE,
        )
    except OSError as exc:
        return type(exc).__name__
    try:
        async with asyncio.timeout(RUN_LIMIT_S):
            _, err = await proc.communicate(words.encode())
    except TimeoutError:
        proc.kill()
        await proc.wait()
        return f"no end within {RUN_LIMIT_S:g} s: stopped"
    if proc.returncode:
        return f"exit {proc.returncode}: {err.decode(errors='replace').strip()[:200]}"
    return None


async def run(argv: list[str], words: str, chat: str) -> str | None:
    """Hand the chat its turn; None when it took it (now, or queued as its next turn), else a short reason (never the words)."""
    lock = _chats.setdefault(chat, asyncio.Lock())
    if lock.locked():
        _pending.setdefault(chat, []).append(words)  # its running turn takes these next, in order
        return None
    async with lock:
        todo: str | None = words
        while todo is not None:
            failed = await _once(argv, todo)
            if failed is not None:
                return failed  # the caller keeps the words for the chat's next listen; _pending is kept too
            queued = _pending.pop(chat, [])
            todo = "\n\n".join(queued) if queued else None
    return None
