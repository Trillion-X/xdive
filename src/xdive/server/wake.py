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
import time
import uuid
from dataclasses import dataclass, field
from importlib.resources import files
from pathlib import Path
from typing import Any, Callable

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


# Cached canonical harness catalog (`tools/route-model-calls/read-data/agent-harnesses.json`), keyed by (path, mtime).
_HARNESS_CATALOG_CACHE: tuple[str, float, list[dict[str, Any]]] | None = None
_BUSY_PROBE_CACHE: dict[str, tuple[float, bool]] = {}
DEFAULT_BUSY_PROBE_CACHE_TTL_S = 1.0


def _harness_catalog_path(*, catalog_path: Path | None = None) -> Path | None:
    if catalog_path is not None:
        p = Path(catalog_path)
        return p if p.is_file() else None
    env_catalog = os.environ.get("XDIVE_HARNESS_CATALOG")
    if env_catalog:
        p = Path(env_catalog).expanduser()
        if p.is_file():
            return p
    rel = str(RULES.get("harness_catalog") or "route-model-calls/read-data/agent-harnesses.json").strip()
    if not rel:
        return None
    candidates: list[Path] = [
        tools_root.root() / rel,
        PROJECT_ROOT / "tools" / rel,
    ]
    env_reg = os.environ.get("XDIVE_TOOL_REGISTRY")
    if env_reg:
        candidates.append(Path(env_reg).expanduser() / "tools" / rel)
    for cand in candidates:
        if cand.is_file():
            return cand
    return None


def load_harness_catalog(*, catalog_path: Path | None = None) -> list[dict[str, Any]]:
    """Load canonical 22+ harness definitions from DATA `agent-harnesses.json` (cached by mtime)."""
    global _HARNESS_CATALOG_CACHE
    target = _harness_catalog_path(catalog_path=catalog_path)
    if target is None:
        return []
    try:
        mtime = target.stat().st_mtime
    except OSError:
        return []
    key = str(target)
    if (
        catalog_path is None
        and _HARNESS_CATALOG_CACHE is not None
        and _HARNESS_CATALOG_CACHE[0] == key
        and _HARNESS_CATALOG_CACHE[1] == mtime
    ):
        return _HARNESS_CATALOG_CACHE[2]
    try:
        raw = json.loads(target.read_text(encoding="utf-8"))
        items = raw.get("harnesses") if isinstance(raw, dict) else raw
        rows = [dict(it) for it in items if isinstance(it, dict) and it.get("id")] if isinstance(items, list) else []
    except (OSError, ValueError):
        rows = []
    if catalog_path is None:
        _HARNESS_CATALOG_CACHE = (key, mtime, rows)
    return rows


def _harness_lookup_map(catalog: list[dict[str, Any]]) -> dict[str, dict[str, Any]]:
    by_key: dict[str, dict[str, Any]] = {}
    for row in catalog:
        hid = str(row.get("id") or "").strip().lower()
        if hid:
            by_key[hid] = row
        for alias in row.get("aliases") or ():
            if isinstance(alias, str) and alias.strip():
                by_key.setdefault(alias.strip().lower(), row)
    return by_key


def _catalog_route_from_harness(row: dict[str, Any]) -> dict[str, Any] | None:
    hid = str(row.get("id") or "").strip()
    env_keys = [str(k).strip() for k in (row.get("session_env_keys") or ()) if isinstance(k, str) and k.strip()]
    send_cmd = row.get("send_cmd")
    steer_cmd = row.get("steer_cmd")
    busy_probe = row.get("busy_probe")
    if not env_keys:
        return None
    route: dict[str, Any] = {
        "id": hid,
        "harness_id": hid,
        "needs": env_keys,
        "run": list(send_cmd) if isinstance(send_cmd, list) and send_cmd else [],
        "supports_wait_flag": bool(row.get("supports_wait_flag", False)),
        "wait_args": list(row.get("wait_args") or ()),
        "blocks_until_turn_complete": bool(row.get("blocks_until_turn_complete", bool(send_cmd))),
    }
    if isinstance(row.get("wait_args_index"), int):
        route["wait_args_index"] = row["wait_args_index"]
    if isinstance(row.get("ok_exit_codes"), list) and row["ok_exit_codes"]:
        route["ok_exit_codes"] = [int(c) for c in row["ok_exit_codes"]]
    if isinstance(steer_cmd, list) and steer_cmd:
        route["steer"] = list(steer_cmd)
    if isinstance(busy_probe, dict):
        route["busy_probe"] = dict(busy_probe)
    return route


def _catalog_spawn_from_harness(row: dict[str, Any]) -> dict[str, Any] | None:
    hid = str(row.get("id") or "").strip()
    spawn_cmd = row.get("spawn_cmd")
    if not hid or not isinstance(spawn_cmd, list) or not spawn_cmd:
        return None
    aliases = [str(a).strip() for a in (row.get("aliases") or ()) if isinstance(a, str) and a.strip()]
    provider = str(row.get("provider") or "").strip()
    if provider and provider.lower() != hid.lower() and provider not in aliases:
        aliases.append(provider)
    return {
        "id": hid,
        "harness_id": hid,
        "aliases": aliases,
        "what_this_is": f"Spawn a parallel {row.get('name') or hid} worker from canonical agent-harnesses.json.",
        "project_default": ".",
        "run": list(spawn_cmd),
    }


def all_routes(*, catalog_path: Path | None = None) -> list[dict[str, Any]]:
    """Unified route table: `wake.json` routes first (enriched from `agent-harnesses.json`), then remaining catalog harnesses."""
    catalog = load_harness_catalog(catalog_path=catalog_path)
    by_key = _harness_lookup_map(catalog)
    by_needs: dict[tuple[str, ...], dict[str, Any]] = {}
    for h in catalog:
        keys = tuple(str(k) for k in (h.get("session_env_keys") or ()) if isinstance(k, str) and k)
        if keys:
            by_needs[keys] = h

    merged: list[dict[str, Any]] = []
    seen_ids: set[str] = set()
    seen_needs: set[tuple[str, ...]] = set()

    for raw_row in RULES.get("routes", ()):
        if not isinstance(raw_row, dict):
            continue
        row = dict(raw_row)
        needs = tuple(str(n) for n in (row.get("needs") or ()) if isinstance(n, str) and n)
        matched_h = (
            by_key.get(str(row.get("harness_id") or "").strip().lower())
            or by_key.get(str(row.get("id") or "").strip().lower())
        )
        if matched_h is None and needs in by_needs:
            cand = by_needs[needs]
            run_spec = row.get("run")
            run_bin = Path(str(run_spec[0])).name.lower() if isinstance(run_spec, list) and run_spec else ""
            cand_bins = {str(b).strip().lower() for b in (cand.get("binaries") or ()) if isinstance(b, str)}
            if run_bin and run_bin in cand_bins:
                matched_h = cand
        if matched_h is not None:
            row.setdefault("harness_id", matched_h.get("id"))
            if "supports_wait_flag" not in row and "supports_wait_flag" in matched_h:
                row["supports_wait_flag"] = bool(matched_h["supports_wait_flag"])
            if "wait_args" not in row and isinstance(matched_h.get("wait_args"), list):
                row["wait_args"] = list(matched_h["wait_args"])
            if "wait_args_index" not in row and isinstance(matched_h.get("wait_args_index"), int):
                row["wait_args_index"] = matched_h["wait_args_index"]
            if "ok_exit_codes" not in row and isinstance(matched_h.get("ok_exit_codes"), list):
                row["ok_exit_codes"] = list(matched_h["ok_exit_codes"])
            if "blocks_until_turn_complete" not in row and "blocks_until_turn_complete" in matched_h:
                row["blocks_until_turn_complete"] = bool(matched_h["blocks_until_turn_complete"])
            if "steer" not in row and isinstance(matched_h.get("steer_cmd"), list) and matched_h["steer_cmd"]:
                row["steer"] = list(matched_h["steer_cmd"])
            if "busy_probe" not in row and isinstance(matched_h.get("busy_probe"), dict):
                row["busy_probe"] = dict(matched_h["busy_probe"])
        merged.append(row)
        if row.get("id"):
            seen_ids.add(str(row["id"]).strip().lower())
        if row.get("harness_id"):
            seen_ids.add(str(row["harness_id"]).strip().lower())
        if needs:
            seen_needs.add(needs)

    for h in catalog:
        hid = str(h.get("id") or "").strip().lower()
        cat_route = _catalog_route_from_harness(h)
        if cat_route is None:
            continue
        needs = tuple(cat_route["needs"])
        if hid in seen_ids or needs in seen_needs:
            continue
        merged.append(cat_route)
        seen_ids.add(hid)
        seen_needs.add(needs)

    return merged


def all_spawn_routes(*, catalog_path: Path | None = None) -> list[dict[str, Any]]:
    """Unified spawn routes: `wake.json` `spawn_routes` first, then all remaining spawn-capable catalog harnesses."""
    raw_routes = RULES.get("spawn_routes")
    if not isinstance(raw_routes, list) or not raw_routes:
        legacy = RULES.get("spawn")
        raw_routes = [legacy] if isinstance(legacy, dict) else []

    merged: list[dict[str, Any]] = []
    seen_ids: set[str] = set()
    for raw in raw_routes:
        if not isinstance(raw, dict) or not raw.get("run"):
            continue
        row = dict(raw)
        merged.append(row)
        for k in (row.get("id"), row.get("harness_id")):
            if isinstance(k, str) and k.strip():
                seen_ids.add(k.strip().lower())

    for h in load_harness_catalog(catalog_path=catalog_path):
        hid = str(h.get("id") or "").strip().lower()
        if not hid or hid in seen_ids:
            continue
        spec = _catalog_spawn_from_harness(h)
        if spec is not None:
            merged.append(spec)
            seen_ids.add(hid)

    return merged


def _interpolate_argv(template: list[str], values: dict[str, str]) -> list[str]:
    return [re.sub(r"\{(\w+)\}", lambda m: values.get(m.group(1), m.group(0)), str(a)) for a in template]


def _apply_wait_args(argv: list[str], route: dict[str, Any], *, wait: bool = True) -> list[str]:
    """Inject DATA-declared `wait_args` (e.g. `--wait` for `t3-thread`) when `supports_wait_flag` is True."""
    if not wait or not route.get("supports_wait_flag"):
        return list(argv)
    raw_wait = route.get("wait_args")
    if not isinstance(raw_wait, list) or not raw_wait:
        return list(argv)
    to_add = [str(flag) for flag in raw_wait if str(flag) and str(flag) not in argv]
    if not to_add:
        return list(argv)
    out = list(argv)
    idx = route.get("wait_args_index")
    if isinstance(idx, int) and 1 <= idx <= len(out):
        out[idx:idx] = to_add
        return out
    if len(out) >= 2 and out[-1] == "-":
        out[-1:-1] = to_add
        return out
    out.extend(to_add)
    return out


def resolve_harness(
    harness_id_or_alias: str,
    *,
    where: dict[str, str] | None = None,
    project: str | None = None,
    title: str = "Parallel task",
    wait: bool = True,
    catalog_path: Path | None = None,
) -> dict[str, Any] | None:
    """Resolve ANY harness from canonical `agent-harnesses.json` (+ `wake.json` routes) into its full dispatch spec."""
    wanted = str(harness_id_or_alias or "").strip().lower()
    if not wanted:
        return None
    catalog = load_harness_catalog(catalog_path=catalog_path)
    matched: dict[str, Any] | None = None
    for row in catalog:
        keys = [str(row.get("id") or "").strip().lower()]
        keys.extend(str(a).strip().lower() for a in (row.get("aliases") or ()) if isinstance(a, str))
        if wanted in keys:
            matched = row
            break
    if matched is None:
        return None

    env_keys = [str(k) for k in (matched.get("session_env_keys") or ()) if isinstance(k, str) and k]
    send_tmpl = matched.get("send_cmd")
    spawn_tmpl = matched.get("spawn_cmd")
    steer_tmpl = matched.get("steer_cmd")
    busy_probe = dict(matched["busy_probe"]) if isinstance(matched.get("busy_probe"), dict) else None

    # Allow wake.json route overrides to enrich/override matching harness fields.
    hid_lc = str(matched["id"]).strip().lower()
    for r in RULES.get("routes", ()):
        if not isinstance(r, dict):
            continue
        r_hid = str(r.get("harness_id") or r.get("id") or "").strip().lower()
        if r_hid == hid_lc or (env_keys and list(r.get("needs") or []) == env_keys):
            if isinstance(r.get("run"), list) and r["run"]:
                send_tmpl = list(r["run"])
            if isinstance(r.get("steer"), list) and r["steer"]:
                steer_tmpl = list(r["steer"])
            if isinstance(r.get("busy_probe"), dict):
                busy_probe = dict(r["busy_probe"])
            break

    vals = dict(where or {})
    if project is not None:
        vals.setdefault("project", project)
    vals.setdefault("title", re.sub(r"\s+", " ", (title or "Parallel task").strip())[:80] or "Parallel task")

    send_cmd = None
    if isinstance(send_tmpl, list) and send_tmpl:
        send_cmd = _interpolate_argv(send_tmpl, vals) if where else list(send_tmpl)
        send_cmd = _apply_wait_args(send_cmd, matched, wait=wait)

    spawn_cmd = None
    if isinstance(spawn_tmpl, list) and spawn_tmpl:
        spawn_cmd = _interpolate_argv(spawn_tmpl, vals) if project is not None else list(spawn_tmpl)

    steer_cmd = None
    if isinstance(steer_tmpl, list) and steer_tmpl:
        steer_cmd = _interpolate_argv(steer_tmpl, vals) if where else list(steer_tmpl)

    return {
        "id": matched["id"],
        "name": matched.get("name") or matched["id"],
        "provider": matched.get("provider") or matched["id"],
        "category": matched.get("category") or "protocol",
        "protocols": list(matched.get("protocols") or ()),
        "aliases": list(matched.get("aliases") or ()),
        "session_env_keys": env_keys,
        "send_cmd": send_cmd,
        "spawn_cmd": spawn_cmd,
        "steer_cmd": steer_cmd,
        "busy_probe": busy_probe,
        "supports_wait_flag": bool(matched.get("supports_wait_flag", False)),
        "wait_args": list(matched.get("wait_args") or ()),
        "wait_args_index": matched.get("wait_args_index"),
        "ok_exit_codes": list(matched.get("ok_exit_codes") or [0]),
        "blocks_until_turn_complete": bool(matched.get("blocks_until_turn_complete", False)),
        "default_socket_env": matched.get("default_socket_env"),
    }


def list_harness_dispatch_specs(*, catalog_path: Path | None = None) -> list[dict[str, Any]]:
    """Return unified DATA dispatch specs for every harness in `agent-harnesses.json` (all 22+ harnesses)."""
    out: list[dict[str, Any]] = []
    for row in load_harness_catalog(catalog_path=catalog_path):
        spec = resolve_harness(str(row["id"]), catalog_path=catalog_path)
        if spec is not None:
            out.append(spec)
    return out


def where_for_actor(actor: Any) -> dict[str, str]:
    """Derive a clean `where` env map for a `LiveActor` (existing `.where` enriched from DATA `session_env_keys`)."""
    existing = clean_where(getattr(actor, "where", None))
    if existing:
        return existing
    session_id = getattr(actor, "session_id", None)
    if not isinstance(session_id, str) or not SAFE_ID.match(session_id):
        return {}
    for candidate in (getattr(actor, "harness_id", None), getattr(actor, "provider", None)):
        if not isinstance(candidate, str) or not candidate.strip():
            continue
        spec = resolve_harness(candidate.strip())
        if spec and spec["session_env_keys"]:
            return {spec["session_env_keys"][0]: session_id}
    return {}


def needs_keys() -> tuple[str, ...]:
    """Every environment/session key declared by `wake.json` + `agent-harnesses.json` (open DATA list, zero hardcoded harnesses)."""
    seen: list[str] = []
    for row in all_routes():
        for name in row.get("needs", ()):
            if isinstance(name, str) and name and name not in seen:
                seen.append(name)
    return tuple(seen)


def where_of(env=os.environ) -> dict[str, str]:
    """The chat ids this process inherited that some route needs."""
    names = set(needs_keys())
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


def route_for(where: dict[str, str], *, require_binary: bool = False) -> dict[str, Any] | None:
    """Return the first matching route row for `where` across unified `wake.json` + `agent-harnesses.json`."""
    if not isinstance(where, dict) or not where:
        return None
    path = _search_path() if require_binary else None
    for row in all_routes():
        needs = row.get("needs") or ()
        if not needs or not all(n in where for n in needs):
            continue
        run_spec = row.get("run")
        if require_binary:
            if not isinstance(run_spec, list) or not run_spec:
                continue
            if shutil.which(run_spec[0], path=path) is None:
                continue
        return row
    return None


def command(where: dict[str, str], *, wait: bool = True) -> list[str] | None:
    """The first route this chat has, filled in (with DATA `wait_args` when `wait=True`) and found on this Mac, else None."""
    if not isinstance(where, dict) or not where:
        return None
    path = _search_path()
    for row in all_routes():
        needs = row.get("needs") or ()
        run_spec = row.get("run")
        if not needs or not isinstance(run_spec, list) or not run_spec:
            continue
        if not all(n in where for n in needs):
            continue
        program = shutil.which(run_spec[0], path=path)
        if program is None:
            continue
        argv = [program, *(re.sub(r"\{(\w+)\}", lambda m: where[m.group(1)], a) for a in run_spec[1:])]
        return _apply_wait_args(argv, row, wait=wait)
    return None


def steer_command(where: dict[str, str]) -> list[str] | None:
    """Optional DATA-declared `steer` command for a live-steerable route, else None (turn-based)."""
    if not isinstance(where, dict) or not where:
        return None
    path = _search_path()
    for row in all_routes():
        needs = row.get("needs") or ()
        if not needs or not all(n in where for n in needs):
            continue
        steer_spec = row.get("steer")
        if not isinstance(steer_spec, list) or not steer_spec:
            return None
        program = shutil.which(steer_spec[0], path=path)
        if program is None:
            return None
        return [program, *(re.sub(r"\{(\w+)\}", lambda m: where[m.group(1)], a) for a in steer_spec[1:])]
    return None


def busy_probe_command(where: dict[str, str]) -> tuple[list[str], dict[str, Any]] | None:
    """Optional DATA-declared live busy-status probe command for `where`, else None."""
    if not isinstance(where, dict) or not where:
        return None
    row = route_for(where)
    if row is None:
        return None
    probe = row.get("busy_probe")
    if not isinstance(probe, dict) or probe.get("kind") != "command":
        return None
    cmd = probe.get("cmd")
    if not isinstance(cmd, list) or not cmd:
        return None
    program = shutil.which(str(cmd[0]), path=_search_path())
    if program is None:
        return None
    argv = [program, *(re.sub(r"\{(\w+)\}", lambda m: where.get(m.group(1), ""), str(a)) for a in cmd[1:])]
    return argv, probe


def _extract_json_path(obj: Any, dotted_path: str) -> Any:
    cur = obj
    for part in dotted_path.split("."):
        if isinstance(cur, dict) and part in cur:
            cur = cur[part]
        else:
            return None
    return cur


def _interpret_probe_output(raw: str, probe_cfg: dict[str, Any]) -> bool | None:
    text = (raw or "").strip()
    if not text:
        return None
    busy_vals = {str(s).strip().lower() for s in (probe_cfg.get("busy_statuses") or ("running", "busy", "working"))}
    idle_vals = {str(s).strip().lower() for s in (probe_cfg.get("idle_statuses") or ("idle", "ready", "completed", "done"))}
    paths = [str(p) for p in (probe_cfg.get("status_paths") or ("status", "state"))]

    parsed: Any = None
    try:
        parsed = json.loads(text[text.find("{"):] if "{" in text else text)
    except ValueError:
        parsed = None

    if isinstance(parsed, dict):
        if isinstance(parsed.get("busy"), bool):
            return parsed["busy"]
        if isinstance(parsed.get("in_flight"), bool):
            return parsed["in_flight"]
        for p in paths:
            val = _extract_json_path(parsed, p)
            if isinstance(val, bool):
                return val
            if isinstance(val, str) and val.strip():
                norm = val.strip().lower()
                if norm in busy_vals:
                    return True
                if norm in idle_vals:
                    return False
    else:
        low = text.lower()
        for b in busy_vals:
            if re.search(rf"\b{re.escape(b)}\b", low):
                return True
        for i in idle_vals:
            if re.search(rf"\b{re.escape(i)}\b", low):
                return False
    return None


async def _run_busy_probe(argv: list[str], timeout_s: float) -> str | None:
    try:
        proc = await asyncio.create_subprocess_exec(
            *argv,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
    except OSError:
        return None
    try:
        async with asyncio.timeout(max(0.1, float(timeout_s))):
            out, _ = await proc.communicate()
    except TimeoutError:
        proc.kill()
        await proc.wait()
        return None
    if proc.returncode != 0:
        return None
    return out.decode(errors="replace")


async def probe_busy(
    where: dict[str, str],
    *,
    chat: str | None = None,
    force: bool = False,
    timeout_s: float | None = None,
    cache_ttl_s: float = DEFAULT_BUSY_PROBE_CACHE_TTL_S,
) -> bool:
    """Real live busy check combining atomic mailbox state + optional DATA-declared harness status probe."""
    if chat and is_busy(chat) and not force:
        return True
    probe_spec = busy_probe_command(where)
    if probe_spec is None:
        return bool(chat and is_busy(chat))
    argv, cfg = probe_spec
    cache_key = "\0".join(argv)
    now = time.monotonic()
    if not force and cache_ttl_s > 0:
        cached = _BUSY_PROBE_CACHE.get(cache_key)
        if cached is not None and (now - cached[0]) < cache_ttl_s:
            probed = cached[1]
            if chat:
                if probed:
                    set_worker_busy(chat, True)
                return bool(probed or is_busy(chat))
            return probed

    eff_timeout = float(timeout_s if timeout_s is not None else cfg.get("timeout_s", 2.0))
    raw = await _run_busy_probe(argv, eff_timeout)
    verdict = _interpret_probe_output(raw or "", cfg) if raw is not None else None
    if verdict is not None:
        _BUSY_PROBE_CACHE[cache_key] = (now, verdict)
        if chat:
            box = _mailbox(chat)
            if verdict:
                set_worker_busy(chat, True)
            elif box.external_busy and not box.in_flight:
                await mark_worker_idle(chat)
        return bool(verdict or (chat and is_busy(chat)))
    return bool(chat and is_busy(chat))


def spawn_command(
    project: str | None = None,
    title: str = "Parallel task",
    harness: str | None = None,
) -> list[str] | None:
    """Command to start a fresh parallel agent worker from unified DATA `spawn_routes` + `agent-harnesses.json`."""
    routes = all_spawn_routes()
    if not routes:
        return None
    wanted = (harness or os.environ.get("XDIVE_SPAWN_HARNESS") or "").strip().lower()
    ordered = [r for r in routes if isinstance(r, dict) and r.get("run")]
    if wanted:
        exact: list[dict[str, Any]] = []
        for r in ordered:
            names = [
                str(r.get("id") or "").strip().lower(),
                str(r.get("harness_id") or "").strip().lower(),
            ]
            names.extend(str(a).strip().lower() for a in (r.get("aliases") or ()) if isinstance(a, str))
            if wanted in names:
                exact.append(r)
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


@dataclass
class SpawnHandle:
    """Live tracking record for a non-blocking `spawn_async` parallel worker."""

    spawn_id: str
    actor: str
    argv: list[str]
    harness: str | None = None
    pid: int | None = None
    status: str = "starting"  # starting | running | completed | failed | timed_out
    thread_id: str | None = None
    error: str | None = None
    started_at_ms: int = 0
    finished_at_ms: int | None = None
    task: asyncio.Task | None = field(default=None, repr=False)

    def snapshot(self) -> dict[str, Any]:
        return {
            "spawn_id": self.spawn_id,
            "actor": self.actor,
            "harness": self.harness,
            "pid": self.pid,
            "status": self.status,
            "thread_id": self.thread_id,
            "error": self.error,
            "started_at_ms": self.started_at_ms,
            "finished_at_ms": self.finished_at_ms,
        }


_active_spawns: dict[str, SpawnHandle] = {}


def active_spawns(*, include_finished: bool = True) -> list[dict[str, Any]]:
    """Live snapshot of all fire-and-track parallel worker spawns."""
    rows = _active_spawns.values()
    if not include_finished:
        rows = [h for h in rows if h.status in ("starting", "running")]
    return [h.snapshot() for h in rows]


def reset_spawns() -> None:
    """Clear tracked spawn handles and probe cache (primarily for tests)."""
    _active_spawns.clear()
    _BUSY_PROBE_CACHE.clear()


def _parse_spawn_output(raw: str) -> str | None:
    text = (raw or "").strip()
    if not text:
        return None
    try:
        parsed = json.loads(text[text.find("{"):] if "{" in text else text)
        if isinstance(parsed, dict):
            tid = (
                parsed.get("threadId")
                or parsed.get("thread_id")
                or parsed.get("session_id")
                or parsed.get("conversation_id")
                or parsed.get("id")
            )
            return str(tid) if tid else None
        if isinstance(parsed, str) and parsed.strip():
            return parsed.strip()
    except ValueError:
        return text.splitlines()[-1].strip()
    return None


def is_busy(chat: str) -> bool:
    """True while `chat` currently has an in-flight turn or running async spawn (atomic Pattern 74 busy state)."""
    box = _mailboxes.get(chat)
    if box is not None and (box.in_flight or box.external_busy):
        return True
    return any(h.actor == chat and h.status in ("starting", "running") for h in _active_spawns.values())


async def spawn_async(
    argv: list[str],
    words: str,
    *,
    actor: str = "worker",
    harness: str | None = None,
    timeout_s: float | None = None,
    on_complete: Callable[[SpawnHandle], Any] | None = None,
) -> SpawnHandle:
    """Non-blocking fire-and-track parallel worker spawn.

    Launches the OS subprocess, feeds `words` to stdin, marks `actor` busy immediately,
    and tracks exit/output in a background asyncio task — NEVER blocking the caller for 60s
    so 10-50+ parallel workers launch concurrently in milliseconds.
    """
    spawn_id = f"spawn-{uuid.uuid4().hex[:10]}"
    now_ms = int(_clock_ms())
    handle = SpawnHandle(
        spawn_id=spawn_id,
        actor=actor or spawn_id,
        argv=list(argv),
        harness=harness,
        status="starting",
        started_at_ms=now_ms,
    )
    _active_spawns[spawn_id] = handle
    try:
        proc = await asyncio.create_subprocess_exec(
            *argv,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
    except OSError as exc:
        handle.status = "failed"
        handle.error = type(exc).__name__
        handle.finished_at_ms = int(_clock_ms())
        return handle

    handle.pid = proc.pid
    handle.status = "running"
    set_worker_busy(handle.actor, True)

    if proc.stdin is not None:
        try:
            proc.stdin.write(words.encode())
            await proc.stdin.drain()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            try:
                proc.stdin.close()
            except Exception:
                pass

    limit = float(timeout_s if timeout_s is not None else RUN_LIMIT_S)

    async def _track() -> None:
        try:
            async with asyncio.timeout(limit):
                out, err = await proc.communicate()
            if proc.returncode:
                handle.status = "failed"
                handle.error = f"exit {proc.returncode}: {err.decode(errors='replace').strip()[:200]}"
            else:
                handle.thread_id = _parse_spawn_output(out.decode(errors="replace"))
                handle.status = "completed"
        except TimeoutError:
            proc.kill()
            await proc.wait()
            handle.status = "timed_out"
            handle.error = f"spawn timed out after {limit:g} s"
        except asyncio.CancelledError:
            if proc.returncode is None:
                proc.kill()
                await proc.wait()
            handle.status = "failed"
            handle.error = "cancelled"
            raise
        finally:
            handle.finished_at_ms = int(_clock_ms())
            await mark_worker_idle(handle.actor)
            if on_complete is not None:
                try:
                    res = on_complete(handle)
                    if asyncio.iscoroutine(res):
                        await res
                except Exception:
                    pass

    handle.task = asyncio.get_running_loop().create_task(_track())
    return handle


async def spawn_many_async(specs: list[dict[str, Any]]) -> list[SpawnHandle]:
    """Launch an unbounded batch of N parallel workers concurrently (non-blocking fire-and-track)."""
    coros = [
        spawn_async(
            spec["argv"],
            spec["words"],
            actor=str(spec.get("actor") or f"worker-{idx + 1}"),
            harness=spec.get("harness"),
            timeout_s=spec.get("timeout_s"),
            on_complete=spec.get("on_complete"),
        )
        for idx, spec in enumerate(specs)
    ]
    return list(await asyncio.gather(*coros))


async def wait_spawns(
    handles: list[SpawnHandle] | None = None,
    *,
    timeout_s: float | None = None,
) -> list[SpawnHandle]:
    """Await completion of background `spawn_async` handles (for callers/tests that want final results)."""
    targets = list(handles) if handles is not None else list(_active_spawns.values())
    tasks = [h.task for h in targets if h.task is not None and not h.task.done()]
    if tasks:
        if timeout_s is not None:
            async with asyncio.timeout(timeout_s):
                await asyncio.gather(*tasks, return_exceptions=True)
        else:
            await asyncio.gather(*tasks, return_exceptions=True)
    return targets


async def spawn(
    argv: list[str],
    words: str,
    *,
    fire_and_track: bool = False,
    actor: str = "worker",
    harness: str | None = None,
) -> tuple[str | None, str | None]:
    """Launch a fresh parallel agent worker via `spawn_command`; returns `(session_or_thread_id, error)`.

    When `fire_and_track=True`, delegates to non-blocking `spawn_async` and returns `(spawn_id, error)`
    immediately while tracking the worker in the background.
    """
    if fire_and_track:
        handle = await spawn_async(argv, words, actor=actor, harness=harness)
        return (handle.thread_id or handle.spawn_id if handle.error is None else None), handle.error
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
    thread_id = _parse_spawn_output(out.decode(errors="replace"))
    return thread_id, None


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


# Per-worker Single Coalesced Mailbox + Atomic Quiescence (Pattern 74 + Pattern 67):
# Each worker tracks `in_flight` (monotonic `started_at_ms`) + at most ONE `pending: CoalescedIntent | None` slot.
# While a turn-based worker is busy, rapid utterances NEVER fire additional `wake.command` calls or build a 35-item
# queue — they merge cleanly into the single `pending` slot (capped by size with monotonic timestamps) and flush ONCE
# when the in-flight wake completes or the worker reports idle. If a route declares a DATA `steer` command, busy
# utterances steer immediately.
_MAILBOX_CFG = RULES.get("mailbox") if isinstance(RULES.get("mailbox"), dict) else {}
DEFAULT_PENDING_MAX_CHARS = int(_MAILBOX_CFG.get("max_pending_chars", 8000))
DEFAULT_INCLUDE_MONOTONIC_OFFSETS = bool(_MAILBOX_CFG.get("include_monotonic_offsets", True))


def _default_clock_ms() -> int:
    return time.monotonic_ns() // 1_000_000


_clock_ms: Callable[[], int] = _default_clock_ms


@dataclass
class CoalescedIntent:
    """Single bounded pending slot merging all utterances that arrived while a worker was busy."""

    parts: list[tuple[int, str]] = field(default_factory=list)
    coalesced_turns: int = 0
    dropped_turns: int = 0
    first_at_ms: int = 0
    updated_at_ms: int = 0
    max_chars: int = DEFAULT_PENDING_MAX_CHARS
    argv: list[str] | None = None

    def merge(self, words: str, now_ms: int, *, argv: list[str] | None = None) -> None:
        text = str(words or "").strip()
        if not self.parts and self.coalesced_turns == 0:
            self.first_at_ms = now_ms
        self.updated_at_ms = max(now_ms, self.first_at_ms)
        self.coalesced_turns += 1
        if argv is not None:
            self.argv = list(argv)
        if text:
            self.parts.append((self.updated_at_ms, text))
        self._enforce_cap()

    def _enforce_cap(self) -> None:
        cap = max(64, int(self.max_chars))
        while len(self.parts) > 1 and len(self.render()) > cap:
            self.parts.pop(0)
            self.dropped_turns += 1
        if len(self.parts) == 1 and len(self.parts[0][1]) > cap:
            ts, body = self.parts[0]
            self.parts[0] = (ts, body[: cap - 1].rstrip() + "…")

    def render(self, *, include_monotonic_offsets: bool = DEFAULT_INCLUDE_MONOTONIC_OFFSETS) -> str:
        if not self.parts:
            return ""
        if len(self.parts) == 1 and self.dropped_turns == 0:
            return self.parts[0][1]
        span_s = max(0.0, (self.updated_at_ms - self.first_at_ms) / 1000.0)
        header = f"[coalesced {self.coalesced_turns} turns over {span_s:.1f}s"
        if self.dropped_turns:
            header += f"; {self.dropped_turns} earlier trimmed"
        header += "]"
        lines = [header]
        for ts, text in self.parts:
            if include_monotonic_offsets:
                delta_s = max(0.0, (ts - self.first_at_ms) / 1000.0)
                lines.append(f"[+{delta_s:.1f}s] {text}")
            else:
                lines.append(text)
        rendered = "\n".join(lines)
        cap = max(64, int(self.max_chars))
        if len(rendered) > cap:
            rendered = rendered[: cap - 1].rstrip() + "…"
        return rendered


@dataclass
class WorkerMailbox:
    """Atomic per-worker busy state with at most ONE pending coalesced slot."""

    chat: str
    in_flight: bool = False
    started_at_ms: int | None = None
    pending: CoalescedIntent | None = None
    external_busy: bool = False
    last_argv: list[str] | None = None
    last_error: str | None = None
    total_dispatches: int = 0
    total_coalesced: int = 0
    total_steered: int = 0

    def coalesce(
        self,
        words: str,
        now_ms: int,
        *,
        argv: list[str] | None = None,
        max_chars: int = DEFAULT_PENDING_MAX_CHARS,
    ) -> CoalescedIntent:
        if self.pending is None:
            self.pending = CoalescedIntent(max_chars=max_chars)
        self.pending.merge(words, now_ms, argv=argv)
        self.total_coalesced += 1
        return self.pending

    def pop_pending(self) -> tuple[str, list[str] | None] | None:
        slot = self.pending
        if slot is None:
            return None
        self.pending = None
        rendered = slot.render()
        if not rendered:
            return None
        return rendered, (list(slot.argv) if slot.argv is not None else self.last_argv)

    def snapshot(self, now_ms: int) -> dict[str, Any]:
        busy = self.in_flight or self.external_busy
        elapsed_ms = (
            max(0, now_ms - self.started_at_ms)
            if busy and self.started_at_ms is not None
            else None
        )
        return {
            "chat": self.chat,
            "in_flight": busy,
            "started_at_ms": self.started_at_ms if busy else None,
            "elapsed_ms": elapsed_ms,
            "pending_count": 1 if self.pending is not None else 0,
            "coalesced_turns": self.pending.coalesced_turns if self.pending is not None else 0,
            "total_dispatches": self.total_dispatches,
            "total_coalesced": self.total_coalesced,
            "total_steered": self.total_steered,
            "last_error": self.last_error,
        }


_mailboxes: dict[str, WorkerMailbox] = {}


def _mailbox(chat: str) -> WorkerMailbox:
    box = _mailboxes.get(chat)
    if box is None:
        box = WorkerMailbox(chat=chat)
        _mailboxes[chat] = box
    return box


def mailbox_state(chat: str | None = None) -> dict[str, Any]:
    """Live snapshot of per-worker Single Coalesced Mailbox state (for status/control socket & UI pills)."""
    now_ms = int(_clock_ms())
    if chat is not None:
        box = _mailboxes.get(chat)
        if box is None:
            return {
                "chat": chat,
                "in_flight": False,
                "started_at_ms": None,
                "elapsed_ms": None,
                "pending_count": 0,
                "coalesced_turns": 0,
                "total_dispatches": 0,
                "total_coalesced": 0,
                "total_steered": 0,
                "last_error": None,
            }
        return box.snapshot(now_ms)

    workers = {cid: box.snapshot(now_ms) for cid, box in _mailboxes.items()}
    in_flight_workers = [cid for cid, snap in workers.items() if snap["in_flight"]]
    return {
        "in_flight": bool(in_flight_workers),
        "in_flight_count": len(in_flight_workers),
        "in_flight_workers": in_flight_workers,
        "pending_count": sum(snap["pending_count"] for snap in workers.values()),
        "coalesced_turns": sum(snap["coalesced_turns"] for snap in workers.values()),
        "total_dispatches": sum(snap["total_dispatches"] for snap in workers.values()),
        "total_coalesced": sum(snap["total_coalesced"] for snap in workers.values()),
        "total_steered": sum(snap["total_steered"] for snap in workers.values()),
        "workers": workers,
    }


def set_worker_busy(chat: str, busy: bool) -> dict[str, Any]:
    """Explicitly mark a worker externally busy/idle (e.g. turn-based daemon acknowledged turn)."""
    box = _mailbox(chat)
    now_ms = int(_clock_ms())
    box.external_busy = bool(busy)
    if busy and box.started_at_ms is None:
        box.started_at_ms = now_ms
    elif not busy and not box.in_flight:
        box.started_at_ms = None
    return box.snapshot(now_ms)


def reset_mailboxes(chat: str | None = None) -> None:
    """Clear mailbox state (all workers or one worker); primarily for tests."""
    if chat is None:
        _mailboxes.clear()
    else:
        _mailboxes.pop(chat, None)


async def _once(argv: list[str], words: str, *, ok_exit_codes: tuple[int, ...] = (0,)) -> str | None:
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
    if proc.returncode not in ok_exit_codes:
        return f"exit {proc.returncode}: {err.decode(errors='replace').strip()[:200]}"
    return None


async def _drain_mailbox(
    box: WorkerMailbox,
    initial_argv: list[str],
    initial_words: str,
    *,
    ok_exit_codes: tuple[int, ...] = (0,),
    blocks_until_turn_complete: bool = True,
) -> str | None:
    """Execute `initial_words` and atomically flush at most one coalesced pending batch per quiescence cycle."""
    todo_argv: list[str] = list(initial_argv)
    todo_words: str | None = initial_words
    try:
        while todo_words is not None:
            box.total_dispatches += 1
            failed = await _once(todo_argv, todo_words, ok_exit_codes=ok_exit_codes)
            if failed is not None:
                box.last_error = failed
                return failed  # caller keeps words for next listen; single pending slot is preserved
            if not blocks_until_turn_complete:
                # Non-blocking route (e.g. fire-and-forget daemon): keep external_busy=True until
                # harness probe or explicit mark_worker_idle confirms turn completion (kills 50ms blindspot).
                box.external_busy = True
                return None
            if box.external_busy:
                return None
            nxt = box.pop_pending()
            if nxt is None:
                return None
            todo_words, next_argv = nxt
            if next_argv is not None:
                todo_argv = next_argv
    finally:
        box.in_flight = False
        if not box.external_busy:
            box.started_at_ms = None
    return None


async def mark_worker_idle(chat: str) -> str | None:
    """Report a worker idle and flush its single coalesced pending slot once if present."""
    box = _mailboxes.get(chat)
    if box is None:
        return None
    box.external_busy = False
    if box.in_flight:
        return None
    nxt = box.pop_pending()
    if nxt is None:
        box.started_at_ms = None
        return None
    words, argv = nxt
    if not argv:
        box.started_at_ms = None
        return None
    box.in_flight = True
    box.started_at_ms = int(_clock_ms())
    box.last_argv = list(argv)
    box.last_error = None
    return await _drain_mailbox(box, argv, words)


async def run(
    argv: list[str],
    words: str,
    chat: str,
    *,
    steer_argv: list[str] | None = None,
    ok_exit_codes: tuple[int, ...] | list[int] | None = None,
    blocks_until_turn_complete: bool = True,
) -> str | None:
    """Single Coalesced Mailbox dispatch: idle -> dispatch now; busy + steer -> steer now; busy -> coalesce into 1 slot."""
    box = _mailbox(chat)
    now_ms = int(_clock_ms())
    codes = tuple(int(c) for c in ok_exit_codes) if ok_exit_codes else (0,)
    if box.in_flight or box.external_busy:
        if steer_argv is not None:
            box.total_steered += 1
            return await _once(steer_argv, words, ok_exit_codes=codes)
        box.coalesce(words, now_ms, argv=argv)
        return None
    # Atomic idle -> in_flight transition BEFORE the first await!
    box.in_flight = True
    box.started_at_ms = now_ms
    box.last_argv = list(argv)
    box.last_error = None
    return await _drain_mailbox(
        box,
        argv,
        words,
        ok_exit_codes=codes,
        blocks_until_turn_complete=blocks_until_turn_complete,
    )


_ORIGINAL_SPAWN = spawn
_ORIGINAL_RUN = run
