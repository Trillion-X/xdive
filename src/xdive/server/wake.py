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
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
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


def _search_path(env=None) -> str:
    """PATH augmented with `wake.json`'s `search_path` entries (deduplicated) for GUI/bundled launches."""
    src = os.environ if env is None else env
    parts: list[str] = []
    for raw in [src.get("PATH", ""), *(os.path.expanduser(p) for p in RULES.get("search_path", ()))]:
        for entry in raw.split(os.pathsep):
            if entry and entry not in parts:
                parts.append(entry)
    return os.pathsep.join(parts)


def command(where: dict[str, str]) -> list[str] | None:
    """The first route this chat has, filled in and found on this Mac, else None."""
    path = _search_path()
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
    path = _search_path()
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


_BRIEF_TEXT_LIMIT = 300
_DIRECT_SEEDS_SQL = (
    "SELECT COALESCE(json_agg(row_to_json(q)), '[]'::json) FROM ("
    "SELECT id, words, his_words, "
    "to_char(at AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"') AS at, came_from "
    "FROM public.seeds "
    "WHERE EXISTS (SELECT 1 FROM jsonb_array_elements_text(:'terms_json'::jsonb) AS t(term) "
    "WHERE words ILIKE '%' || t.term || '%' OR his_words ILIKE '%' || t.term || '%') "
    "ORDER BY at DESC LIMIT :lim"
    ") q;\n"
)
_seed_citations_cache: dict[str, object] = {}


def _resolve_tool_path(rel: str) -> Path:
    """Resolve a copied tool path against bundled `tools_root.root()` first, then the repo checkout."""
    rel_tool = rel[len("tools/"):] if rel.startswith("tools/") else rel
    bundled = tools_root.root() / rel_tool
    return bundled if bundled.exists() else (PROJECT_ROOT / rel)


def _load_seed_citations(rel: str):
    path = _resolve_tool_path(rel)
    if not path.is_file():
        return None
    key = str(path)
    mod = _seed_citations_cache.get(key)
    if mod is not None:
        return mod
    spec = importlib.util.spec_from_file_location("_xdive_seed_citations", key)
    if spec is None or spec.loader is None:
        return None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    _seed_citations_cache[key] = mod
    return mod


def _format_brief_block(
    rows: list[dict],
    seed_citations,
    *,
    text_limit: int = _BRIEF_TEXT_LIMIT,
    include_read_instruction: bool = True,
) -> str:
    """Same brief block format as `read-seeds.py brief` so woken agents see identical citations."""
    lines = [f"Newest shared seeds about this line ({len(rows)} rows, newest first; the person's own words):"]
    for row in rows:
        text = " ".join((row.get("words") or "").split())[:text_limit]
        lines.append(f"- {row['id']} | {seed_citations.cst_text(row['at'])} | {text}")
    if not rows:
        lines.append("- (no seed matches this line's words)")
    if include_read_instruction:
        lines.append(
            "Before you state what was decided or what state something is in, read these rows. End your reply with one line "
            'exactly: SEEDS-READ: {"subject": "<the terms>", "read_seed_ids": [<the ids you read, newest first>], '
            '"statement": "<your answer in one sentence>"}. A newer seed undoes an older decision only when it names the decision row in its came_from.replaces.'
        )
    return "\n".join(lines)


def _read_seeds_direct(
    text: str,
    seeds: dict,
    sub_env: dict[str, str],
    *,
    limit: int | None = None,
    text_limit: int = _BRIEF_TEXT_LIMIT,
    include_read_instruction: bool = True,
) -> str | None:
    """Direct vault + psql fallback when `read-seeds.py` (via `trillion` CLI) cannot reach the database."""
    fb = seeds.get("direct_fallback")
    if not isinstance(fb, dict):
        return None
    vault_reader = Path(os.path.expanduser(str(fb.get("vault_reader") or "")))
    password_wrapper = Path(os.path.expanduser(str(fb.get("password_wrapper") or "")))
    database = str(fb.get("database") or "").strip()
    connection_secret = str(fb.get("connection_secret") or f"{database}-connection").strip()
    citations_rel = str(fb.get("citations_module") or "tools/read-the-newest-seeds-about-a-subject/read-data/seed_citations.py")
    psql_bin = shutil.which("psql", path=sub_env.get("PATH", ""))
    if not (database and vault_reader.is_file() and password_wrapper.is_file() and psql_bin):
        return None
    seed_citations = _load_seed_citations(citations_rel)
    if seed_citations is None:
        return None
    terms = seed_citations.terms_of(text)
    if not terms:
        return _format_brief_block([], seed_citations, text_limit=text_limit, include_read_instruction=include_read_instruction)

    timeout_s = float(seeds.get("timeout_s", 120))
    effective_limit = int(limit if limit is not None else seeds.get("limit", 5))
    with tempfile.NamedTemporaryFile("w", suffix=".sql", encoding="utf-8", delete=False) as tf:
        tf.write(_DIRECT_SEEDS_SQL)
        sql_path = tf.name

    vault: subprocess.Popen | None = None
    psql: subprocess.Popen | None = None
    try:
        # Pipe the vault reader straight into `with-the-held-password.py` so the password never enters Python memory.
        vault = subprocess.Popen(
            ["/bin/sh", str(vault_reader), "read", connection_secret],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=sub_env,
        )
        psql = subprocess.Popen(
            [
                sys.executable,
                "-I",
                str(password_wrapper),
                psql_bin,
                f"service={database}",
                "-X",
                "-v",
                "ON_ERROR_STOP=1",
                "-t",
                "-A",
                "-v",
                f"terms_json={json.dumps(terms)}",
                "-v",
                f"lim={effective_limit}",
                "-f",
                sql_path,
            ],
            stdin=vault.stdout,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=sub_env,
        )
        assert vault.stdout is not None
        vault.stdout.close()
        out, psql_err = psql.communicate(timeout=timeout_s)
        vault_err = vault.stderr.read().decode(errors="replace") if vault.stderr else ""
        vault.wait(timeout=5)
        if vault.returncode != 0 or psql.returncode != 0:
            return None
        rows = json.loads((out or "").strip() or "[]")
        if not isinstance(rows, list):
            return None
        for row in rows:
            if isinstance(row.get("came_from"), str):
                row["came_from"] = json.loads(row["came_from"])
        filtered = seed_citations.subject_rows(rows, "|".join(terms))
        return _format_brief_block(
            filtered,
            seed_citations,
            text_limit=text_limit,
            include_read_instruction=include_read_instruction,
        )
    except (OSError, subprocess.SubprocessError, ValueError, KeyError):
        for proc in (psql, vault):
            if proc is not None and proc.poll() is None:
                proc.kill()
                try:
                    proc.wait(timeout=2)
                except subprocess.SubprocessError:
                    pass
        return None
    finally:
        try:
            os.unlink(sql_path)
        except OSError:
            pass


def _short_error(exc: Exception) -> str:
    kind = type(exc).__name__
    if isinstance(exc, subprocess.CalledProcessError):
        detail = ""
        for stream in (exc.stderr, exc.stdout):
            if isinstance(stream, bytes):
                stream = stream.decode(errors="replace")
            if isinstance(stream, str):
                lines = [ln.strip() for ln in stream.splitlines() if ln.strip()]
                if lines:
                    detail = lines[-1]
                    break
        if detail:
            return f"{kind}: {detail[:140]}"
    return kind


def _parse_bool_env(name: str) -> bool | None:
    raw = os.environ.get(name)
    if raw is None or not raw.strip():
        return None
    lowered = raw.strip().lower()
    if lowered in ("1", "true", "yes", "on"):
        return True
    if lowered in ("0", "false", "no", "off"):
        return False
    return None


def seeds_enabled(profile: dict | None = None, *, include_seeds: bool | None = None) -> bool:
    """Explicit opt-in check for attaching shared seeds to woken chat messages (default: False)."""
    if include_seeds is not None:
        return bool(include_seeds)
    env_flag = _parse_bool_env("XDIVE_WAKE_SEEDS")
    if env_flag is not None:
        return env_flag
    if isinstance(profile, dict):
        if isinstance(profile.get("wake_seeds"), bool):
            return profile["wake_seeds"]
        wake_section = profile.get("wake")
        if isinstance(wake_section, dict) and isinstance(wake_section.get("seeds_enabled"), bool):
            return wake_section["seeds_enabled"]
    seeds_cfg = RULES.get("seeds")
    if isinstance(seeds_cfg, dict) and isinstance(seeds_cfg.get("enabled"), bool):
        return seeds_cfg["enabled"]
    return False


def include_metadata(profile: dict | None = None) -> bool:
    """Whether woken chat messages include lightweight time metadata (default: False)."""
    env_flag = _parse_bool_env("XDIVE_WAKE_INCLUDE_METADATA")
    if env_flag is not None:
        return env_flag
    if isinstance(profile, dict):
        wake_section = profile.get("wake")
        if isinstance(wake_section, dict) and isinstance(wake_section.get("include_metadata"), bool):
            return wake_section["include_metadata"]
    return bool(RULES.get("include_metadata", False))


def _short_heard_at(heard_at: str) -> str:
    raw = str(heard_at or "").strip()
    if "T" in raw:
        time_part = raw.split("T", 1)[1]
        for sep in ("+", "-", "Z", "."):
            if sep in time_part:
                time_part = time_part.split(sep, 1)[0]
        if time_part:
            return time_part
    return raw


def _compact_block(block: str, *, limit: int, text_limit: int, include_read_instruction: bool) -> str:
    """Trim a seed brief block down to at most `limit` short rows and drop SEEDS-READ boilerplate unless opted in."""
    out: list[str] = []
    row_count = 0
    for raw_line in block.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if not include_read_instruction and ("SEEDS-READ:" in line or line.startswith("Before you state what was decided")):
            continue
        if line.startswith("- "):
            if row_count >= limit:
                continue
            row_count += 1
            if len(line) > text_limit + 40:
                line = line[: text_limit + 39].rstrip() + "…"
        out.append(line)
    return "\n".join(out)


def seeds_block(
    text: str,
    *,
    limit: int | None = None,
    text_limit: int = _BRIEF_TEXT_LIMIT,
    include_read_instruction: bool = True,
) -> str:
    """The newest shared seeds about the person's words, from the seeds reader (V27); a failure is said, never silent."""
    seeds = RULES["seeds"]
    effective_limit = int(limit if limit is not None else seeds.get("limit", 5))
    run = [os.path.expanduser(part) for part in seeds["run"]]
    if run and run[0] == "python3":
        run[0] = sys.executable
    rel = run[-1]
    custom_reader = os.environ.get("XDIVE_SEEDS_READER")
    if custom_reader:
        run[-1] = custom_reader
    else:
        run[-1] = str(_resolve_tool_path(rel))
    sub_env = {**os.environ, "PATH": _search_path()}
    try:
        done = subprocess.run(
            [*run, "brief", text, "--limit", str(effective_limit)],
            capture_output=True,
            text=True,
            timeout=seeds["timeout_s"],
            check=True,
            env=sub_env,
        )
        block = json.loads(done.stdout[done.stdout.find("{"):])["block"]
        if not include_read_instruction:
            return _compact_block(block, limit=effective_limit, text_limit=text_limit, include_read_instruction=False)
        return block
    except (OSError, subprocess.SubprocessError, ValueError, KeyError) as exc:
        if not custom_reader:
            direct = _read_seeds_direct(
                text,
                seeds,
                sub_env,
                limit=effective_limit,
                text_limit=text_limit,
                include_read_instruction=include_read_instruction,
            )
            if direct is not None:
                return direct
        return f"The shared seeds could not be read just now ({_short_error(exc)}). Say that in your reply before you act."


def _optional_seeds_context(text: str, profile: dict | None = None, *, include_seeds: bool | None = None) -> str:
    if not seeds_enabled(profile, include_seeds=include_seeds):
        return ""
    seeds_cfg = RULES.get("seeds") if isinstance(RULES.get("seeds"), dict) else {}
    mode = str(seeds_cfg.get("mode") or "compact").strip().lower()
    if mode == "reference":
        return "(Context: shared seeds available via tool read-the-newest-seeds-about-a-subject)"
    limit = int(seeds_cfg.get("limit", 5))
    text_limit = int(seeds_cfg.get("compact_text_limit", 120))
    include_instr = bool(seeds_cfg.get("include_read_instruction", False))
    if mode == "full":
        return seeds_block(text, limit=limit, text_limit=_BRIEF_TEXT_LIMIT, include_read_instruction=True)
    return _compact_block(
        seeds_block(text, limit=limit, text_limit=text_limit, include_read_instruction=include_instr),
        limit=limit,
        text_limit=text_limit,
        include_read_instruction=include_instr,
    )


def message(
    heard: dict,
    name: str,
    *,
    include_seeds: bool | None = None,
    profile: dict | None = None,
) -> str:
    """Format a clean, human, minimal woken chat message (shared seeds attached ONLY on explicit opt-in)."""
    text = str(heard.get("text") or "").strip()
    heard_at = str(heard.get("heard_at") or "").strip()
    heard_at_short = _short_heard_at(heard_at)
    with_meta = include_metadata(profile)
    template = (
        str(RULES.get("message_with_metadata") or "[voice · {heard_at_short}] {text}")
        if with_meta and heard_at_short
        else str(RULES.get("message") or "[voice] {text}")
    )
    seed_text = _optional_seeds_context(text, profile, include_seeds=include_seeds)
    rendered = template.format(
        text=text,
        heard_at=heard_at,
        heard_at_short=heard_at_short,
        name=name,
        seeds=seed_text,
    )
    if seed_text and "{seeds}" not in template:
        rendered = f"{rendered}\n\n{seed_text}"
    # Collapse excess blank lines if a custom template carried `{seeds}` while seeds are disabled.
    rendered = re.sub(r"\n{3,}", "\n\n", rendered).strip()
    return rendered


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
