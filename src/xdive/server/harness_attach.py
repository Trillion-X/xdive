"""Auto-attach xdive MCP server across installed local agent harnesses & 1-line call invites.

Single source of truth: every harness ID, alias, MCP config path/format, companion bundle,
CLI resume flag, workspace-arg capability, and terminal app lives in canonical DATA
`tools/route-model-calls/read-data/agent-harnesses.json` (shared with Swift's
`HarnessMCPInstaller.swift`). Adding a harness requires editing ONE DATA file.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import tomllib
from collections.abc import Callable
from pathlib import Path
from typing import Any

from .. import tools_root

BUNDLED_APP_PYTHON = Path("/Applications/xdive.app/Contents/Resources/brain/python/bin/python3")
MCP_ARGS: tuple[str, ...] = ("-I", "-m", "xdive.cli", "mcp")
SERVER_NAME = "xdive"

_CODEX_XDIVE_HEADER_RE = re.compile(r"^\s*\[\s*mcp_servers\.xdive\s*\]\s*(?:#.*)?$")
_TOML_TABLE_HEADER_RE = re.compile(r"^\s*\[")
_TOP_YAML_KEY_RE = re.compile(r"^[A-Za-z0-9_.-]+\s*:")

_HARNESS_CATALOG_CANDIDATES: tuple[Path, ...] = (
    Path("route-model-calls/read-data/harnesses.json"),
    Path("route-model-calls/read-data/agent-harnesses.json"),
)
_EXTRA_BIN_DIRS: tuple[str, ...] = (
    "/opt/homebrew/bin",
    "/usr/local/bin",
)


def resolve_mcp_command(
    *,
    bundled_python: Path | None = None,
    executable: str | None = None,
) -> tuple[str, list[str]]:
    """Return `(command, args)` for running `xdive.cli mcp`."""
    bundled = BUNDLED_APP_PYTHON if bundled_python is None else Path(bundled_python)
    if bundled.is_file() and os.access(bundled, os.X_OK):
        return str(bundled), list(MCP_ARGS)
    return str(executable or sys.executable), list(MCP_ARGS)


def invite_chat_line(port: int = 8765) -> str:
    """Single-line invite prompt that any chat or agent can follow to join the live xdive call."""
    clean_port = int(port)
    return (
        f"Join my live xdive desktop call: use your xdive MCP tools "
        f'(or ~/.xdive/control-{clean_port}.sock) with op "present" '
        f"so we can see, talk, and work together live."
    )


def invite_chat_payload(port: int = 8765) -> dict[str, Any]:
    """Structured control-socket response for `op: "invite_chat_line"`."""
    clean_port = int(port)
    return {
        "ok": True,
        "line": invite_chat_line(clean_port),
        "socket_path": f"~/.xdive/control-{clean_port}.sock",
        "port": clean_port,
    }


def harness_catalog_path(*, catalog_path: Path | None = None) -> Path:
    """Resolve canonical `tools/route-model-calls/read-data/agent-harnesses.json`."""
    if catalog_path is not None:
        return Path(catalog_path)
    env_catalog = os.environ.get("XDIVE_HARNESS_CATALOG")
    if env_catalog and Path(env_catalog).is_file():
        return Path(env_catalog)
    roots: list[Path] = [tools_root.root()]
    env_reg = os.environ.get("XDIVE_TOOL_REGISTRY")
    if env_reg:
        roots.append(Path(env_reg) / "tools")
    for root in roots:
        for rel in _HARNESS_CATALOG_CANDIDATES:
            candidate = root / rel
            if candidate.is_file():
                return candidate
    raise FileNotFoundError("canonical route-model-calls harness catalog json not found")


def _load_catalog_doc(*, catalog_path: Path | None = None) -> dict[str, Any]:
    path = harness_catalog_path(catalog_path=catalog_path)
    raw = json.loads(path.read_text(encoding="utf-8"))
    if isinstance(raw, dict):
        return raw
    if isinstance(raw, list):
        return {"harnesses": raw, "terminal_apps": []}
    return {"harnesses": [], "terminal_apps": []}


def load_harness_catalog_data(*, catalog_path: Path | None = None) -> list[dict[str, Any]]:
    """Load canonical harness catalog entries directly from DATA json (zero hardcoded list)."""
    items = _load_catalog_doc(catalog_path=catalog_path).get("harnesses")
    if not isinstance(items, list):
        return []
    return [dict(item) for item in items if isinstance(item, dict) and item.get("id")]


def load_terminal_apps_data(*, catalog_path: Path | None = None) -> list[dict[str, Any]]:
    """Load canonical terminal app specs directly from DATA json."""
    items = _load_catalog_doc(catalog_path=catalog_path).get("terminal_apps")
    if not isinstance(items, list):
        return []
    return [dict(item) for item in items if isinstance(item, dict) and item.get("id")]


# ------------------------------------------------------------------ Atomic Config Writers


def _atomic_write_text(path: Path, text: str, *, default_mode: int = 0o600) -> None:
    """Atomically write UTF-8 text via temp file + fsync + os.replace, preserving file mode."""
    path.parent.mkdir(parents=True, exist_ok=True)
    mode = default_mode
    if path.exists():
        try:
            mode = path.stat().st_mode & 0o777
        except OSError:
            mode = default_mode

    tmp: Path | None = None
    try:
        fd, tmp_name = tempfile.mkstemp(dir=str(path.parent), prefix=path.name + ".", suffix=".tmp")
        tmp = Path(tmp_name)
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text)
            fh.flush()
            try:
                os.fsync(fh.fileno())
            except OSError:
                pass
        try:
            os.chmod(tmp, mode)
        except OSError:
            pass
        os.replace(tmp, path)
        tmp = None
    finally:
        if tmp is not None:
            tmp.unlink(missing_ok=True)


def _json_entry_matches(existing: Any, *, entry_style: str, command: str, args: list[str]) -> bool:
    if not isinstance(existing, dict):
        return False
    if entry_style == "opencode_local":
        return (
            existing.get("type") == "local"
            and existing.get("command") == [command, *args]
            and existing.get("enabled") is not False
        )
    if entry_style == "t3_transport":
        transport = existing.get("transport")
        return (
            isinstance(transport, dict)
            and transport.get("type") == "stdio"
            and transport.get("command") == command
            and transport.get("args") == args
            and existing.get("enabled") is not False
        )
    base_ok = (
        existing.get("command") == command
        and existing.get("args") == args
        and existing.get("disabled") is not True
        and existing.get("enabled") is not False
    )
    if not base_ok:
        return False
    return entry_style != "stdio_type" or existing.get("type", "stdio") == "stdio"


def _build_json_entry(existing: Any, *, entry_style: str, command: str, args: list[str]) -> dict[str, Any]:
    entry: dict[str, Any] = dict(existing) if isinstance(existing, dict) else {}
    if entry_style == "opencode_local":
        entry["type"] = "local"
        entry["command"] = [command, *args]
        entry["enabled"] = True
        return entry
    if entry_style == "t3_transport":
        entry["enabled"] = True
        entry["transport"] = {"type": "stdio", "command": command, "args": list(args), "env": []}
        return entry
    if entry_style == "stdio_type":
        entry["type"] = "stdio"
    entry["command"] = command
    entry["args"] = list(args)
    if entry.get("disabled") is True:
        entry.pop("disabled", None)
    if entry.get("enabled") is False:
        entry["enabled"] = True
    return entry


def _attach_json_config(
    path: Path,
    *,
    installed: bool,
    servers_key: str,
    entry_style: str,
    command: str,
    args: list[str],
    dry_run: bool = False,
) -> dict[str, Any]:
    """Safely merge `xdive` into any DATA-described JSON MCP config without clobbering existing keys."""
    if not installed:
        return {"path": str(path), "status": "skipped", "reason": "not installed"}

    data: dict[str, Any]
    if path.is_file():
        raw = path.read_text(encoding="utf-8").strip()
        if not raw:
            data = {}
        else:
            try:
                parsed = json.loads(raw)
            except ValueError as exc:
                return {"path": str(path), "status": "skipped", "reason": f"invalid json: {exc}"}
            if not isinstance(parsed, dict):
                return {"path": str(path), "status": "skipped", "reason": "json root is not an object"}
            data = parsed
    else:
        data = {}

    servers = data.get(servers_key)
    if servers is None:
        servers = {}
        data[servers_key] = servers
    elif not isinstance(servers, dict):
        return {"path": str(path), "status": "skipped", "reason": f"{servers_key} is not an object"}

    existing = servers.get(SERVER_NAME)
    if _json_entry_matches(existing, entry_style=entry_style, command=command, args=args):
        return {"path": str(path), "status": "already_attached", "updated": False}

    updated_existing = SERVER_NAME in servers
    servers[SERVER_NAME] = _build_json_entry(existing, entry_style=entry_style, command=command, args=args)

    rendered = json.dumps(data, indent=2, ensure_ascii=False) + "\n"
    if not dry_run:
        _atomic_write_text(path, rendered)
    return {"path": str(path), "status": "attached", "updated": updated_existing}


def _toml_basic_string(value: str) -> str:
    return json.dumps(value, ensure_ascii=False)


def _toml_string_array(values: list[str]) -> str:
    return "[" + ", ".join(_toml_basic_string(v) for v in values) + "]"


def _update_codex_toml_text(raw: str, *, command: str, args: list[str]) -> str:
    """Insert or update `[mcp_servers.xdive]` while preserving all other TOML tables and comments."""
    cmd_line = f"command = {_toml_basic_string(command)}"
    args_line = f"args = {_toml_string_array(args)}"

    lines = raw.splitlines()
    header_idx: int | None = None
    for idx, line in enumerate(lines):
        if _CODEX_XDIVE_HEADER_RE.match(line):
            header_idx = idx
            break

    if header_idx is None:
        block = f"[mcp_servers.{SERVER_NAME}]\n{cmd_line}\n{args_line}\n"
        if not raw.strip():
            return block
        sep = "\n\n" if not raw.endswith("\n\n") else ""
        if raw.endswith("\n") and not raw.endswith("\n\n"):
            sep = "\n"
        return raw + sep + block

    end_idx = len(lines)
    for idx in range(header_idx + 1, len(lines)):
        if _TOML_TABLE_HEADER_RE.match(lines[idx]):
            end_idx = idx
            break

    section_lines = lines[header_idx + 1 : end_idx]
    kept: list[str] = []
    replaced_cmd = False
    replaced_args = False
    for line in section_lines:
        stripped = line.strip()
        if re.match(r"^command\s*=", stripped):
            if not replaced_cmd:
                kept.append(cmd_line)
                replaced_cmd = True
            continue
        if re.match(r"^args\s*=", stripped):
            if not replaced_args:
                kept.append(args_line)
                replaced_args = True
            continue
        if re.match(r"^enabled\s*=\s*false\b", stripped):
            kept.append("enabled = true")
            continue
        kept.append(line)

    trailing_blanks: list[str] = []
    while kept and not kept[-1].strip():
        trailing_blanks.append(kept.pop())
    if not replaced_cmd:
        kept.insert(0, cmd_line)
    if not replaced_args:
        insert_pos = 1 if kept and kept[0] == cmd_line else len(kept)
        kept.insert(insert_pos, args_line)
    kept.extend(reversed(trailing_blanks))

    rebuilt = lines[: header_idx + 1] + kept + lines[end_idx:]
    return "\n".join(rebuilt).rstrip("\n") + "\n"


def _attach_toml_config(
    path: Path,
    *,
    installed: bool,
    servers_key: str,
    command: str,
    args: list[str],
    dry_run: bool = False,
) -> dict[str, Any]:
    """Safely merge `[mcp_servers.xdive]` into TOML config with round-trip TOML validation."""
    if not installed:
        return {"path": str(path), "status": "skipped", "reason": "not installed"}

    raw = ""
    data: dict[str, Any] = {}
    if path.is_file():
        raw = path.read_text(encoding="utf-8")
        if raw.strip():
            try:
                data = tomllib.loads(raw)
            except tomllib.TOMLDecodeError as exc:
                return {"path": str(path), "status": "skipped", "reason": f"invalid toml: {exc}"}

    mcp_servers = data.get(servers_key)
    existing = mcp_servers.get(SERVER_NAME) if isinstance(mcp_servers, dict) else None
    if (
        isinstance(existing, dict)
        and existing.get("command") == command
        and existing.get("args") == args
        and existing.get("enabled") is not False
    ):
        return {"path": str(path), "status": "already_attached", "updated": False}

    updated_text = _update_codex_toml_text(raw, command=command, args=args)
    try:
        verified = tomllib.loads(updated_text)
    except tomllib.TOMLDecodeError as exc:
        return {"path": str(path), "status": "skipped", "reason": f"toml verification failed: {exc}"}

    v_entry = (verified.get(servers_key) or {}).get(SERVER_NAME)
    if not isinstance(v_entry, dict) or v_entry.get("command") != command or v_entry.get("args") != args:
        return {"path": str(path), "status": "skipped", "reason": "toml verification mismatch"}

    if not dry_run:
        _atomic_write_text(path, updated_text)
    return {"path": str(path), "status": "attached", "updated": existing is not None}


def _unquote_yaml_scalar(raw: str) -> str:
    val = raw.strip()
    if len(val) >= 2 and ((val[0] == '"' and val[-1] == '"') or (val[0] == "'" and val[-1] == "'")):
        if val[0] == '"':
            try:
                parsed = json.loads(val)
                if isinstance(parsed, str):
                    return parsed
            except ValueError:
                pass
        return val[1:-1]
    return val


def _parse_yaml_xdive_block(block_lines: list[str]) -> tuple[str | None, list[str] | None]:
    found_cmd: str | None = None
    found_args: list[str] | None = None
    i = 0
    while i < len(block_lines):
        stripped = block_lines[i].strip()
        if not stripped or stripped.startswith("#"):
            i += 1
            continue
        if stripped.startswith("command:"):
            found_cmd = _unquote_yaml_scalar(stripped.split(":", 1)[1])
            i += 1
            continue
        if stripped.startswith("args:"):
            rest = stripped.split(":", 1)[1].strip()
            if rest.startswith("[") and rest.endswith("]"):
                try:
                    parsed = json.loads(rest)
                    if isinstance(parsed, list) and all(isinstance(x, str) for x in parsed):
                        found_args = parsed
                except ValueError:
                    inner = rest[1:-1].strip()
                    found_args = [_unquote_yaml_scalar(p) for p in inner.split(",") if p.strip()] if inner else []
                i += 1
                continue
            items: list[str] = []
            j = i + 1
            while j < len(block_lines):
                s = block_lines[j].strip()
                if not s or s.startswith("#"):
                    j += 1
                    continue
                if s.startswith("- "):
                    items.append(_unquote_yaml_scalar(s[2:]))
                    j += 1
                    continue
                break
            found_args = items
            i = j
            continue
        i += 1
    return found_cmd, found_args


def _attach_yaml_config(
    path: Path,
    *,
    installed: bool,
    servers_key: str,
    command: str,
    args: list[str],
    dry_run: bool = False,
) -> dict[str, Any]:
    """Safely merge `mcp_servers.xdive` into YAML config (stdlib-only, preserves comments)."""
    if not installed:
        return {"path": str(path), "status": "skipped", "reason": "not installed"}

    raw = path.read_text(encoding="utf-8") if path.is_file() else ""
    lines = raw.splitlines()
    cmd_yaml = json.dumps(command, ensure_ascii=False)
    args_yaml = json.dumps(args, ensure_ascii=False)

    def _xdive_block(indent: int) -> list[str]:
        pad = " " * indent
        inner = " " * (indent + 2)
        return [f"{pad}{SERVER_NAME}:", f"{inner}command: {cmd_yaml}", f"{inner}args: {args_yaml}"]

    key_re = re.compile(rf"^{re.escape(servers_key)}\s*:")
    mcp_idx = next((idx for idx, line in enumerate(lines) if key_re.match(line)), None)
    updated_existing = False

    if mcp_idx is None:
        new_block = [f"{servers_key}:", *_xdive_block(2)]
        if not raw.strip():
            updated_text = "\n".join(new_block) + "\n"
        else:
            sep = "\n\n" if not raw.endswith("\n") else ("\n" if not raw.endswith("\n\n") else "")
            updated_text = raw + sep + "\n".join(new_block) + "\n"
    else:
        end_idx = len(lines)
        for idx in range(mcp_idx + 1, len(lines)):
            if lines[idx] and not lines[idx][0].isspace() and _TOP_YAML_KEY_RE.match(lines[idx]):
                end_idx = idx
                break

        header_rest = lines[mcp_idx].split(":", 1)[1].strip()
        if header_rest in ("{}", "null", "~"):
            lines[mcp_idx] = f"{servers_key}:"

        child_indent: int | None = None
        xdive_start: int | None = None
        xdive_end: int | None = None
        for idx in range(mcp_idx + 1, end_idx):
            line = lines[idx]
            stripped = line.strip()
            if not stripped or stripped.startswith("#"):
                continue
            indent = len(line) - len(line.lstrip(" "))
            if indent <= 0:
                continue
            if child_indent is None:
                child_indent = indent
            if indent == child_indent and re.match(r"^[A-Za-z0-9_.-]+\s*:", stripped):
                if stripped.startswith(f"{SERVER_NAME}:"):
                    xdive_start = idx
                    xdive_end = end_idx
                    for j in range(idx + 1, end_idx):
                        s = lines[j].strip()
                        if not s or s.startswith("#"):
                            continue
                        if len(lines[j]) - len(lines[j].lstrip(" ")) <= indent:
                            xdive_end = j
                            break
                    break
        effective_indent = child_indent if child_indent is not None else 2

        if xdive_start is not None and xdive_end is not None:
            cur_cmd, cur_args = _parse_yaml_xdive_block(lines[xdive_start + 1 : xdive_end])
            if cur_cmd == command and cur_args == args:
                return {"path": str(path), "status": "already_attached", "updated": False}
            updated_existing = True
            rebuilt = lines[:xdive_start] + _xdive_block(effective_indent) + lines[xdive_end:]
            updated_text = "\n".join(rebuilt).rstrip("\n") + "\n"
        else:
            insert_at = end_idx
            while insert_at > mcp_idx + 1 and not lines[insert_at - 1].strip():
                insert_at -= 1
            rebuilt = lines[:insert_at] + _xdive_block(effective_indent) + lines[insert_at:]
            updated_text = "\n".join(rebuilt).rstrip("\n") + "\n"

    try:
        import yaml  # type: ignore[import-not-found]
    except ImportError:
        yaml = None
    if yaml is not None:
        try:
            loaded = yaml.safe_load(updated_text)
        except Exception as exc:
            return {"path": str(path), "status": "skipped", "reason": f"yaml verification failed: {exc}"}
        if not isinstance(loaded, dict) or not isinstance((loaded.get(servers_key) or {}).get(SERVER_NAME), dict):
            return {"path": str(path), "status": "skipped", "reason": "yaml verification mismatch"}

    if not dry_run:
        _atomic_write_text(path, updated_text)
    return {"path": str(path), "status": "attached", "updated": updated_existing}


def _attach_from_spec(
    root: Path,
    spec: dict[str, Any],
    *,
    command: str,
    args: list[str],
    dry_run: bool = False,
) -> dict[str, Any]:
    rel_path = str(spec["config_path"])
    path = root / rel_path
    require_file = bool(spec.get("require_config_file", False))
    detect_dirs = [root / str(d) for d in (spec.get("detect_dirs") or [])]
    if require_file:
        installed = path.is_file()
    else:
        installed = path.is_file() or any(d.is_dir() for d in detect_dirs)

    fmt = str(spec.get("format") or "json").lower()
    servers_key = str(spec.get("servers_key") or ("mcp_servers" if fmt in ("toml", "yaml") else "mcpServers"))
    entry_style = str(spec.get("entry_style") or "standard")

    if fmt == "toml":
        return _attach_toml_config(
            path, installed=installed, servers_key=servers_key, command=command, args=args, dry_run=dry_run
        )
    if fmt == "yaml":
        return _attach_yaml_config(
            path, installed=installed, servers_key=servers_key, command=command, args=args, dry_run=dry_run
        )
    return _attach_json_config(
        path,
        installed=installed,
        servers_key=servers_key,
        entry_style=entry_style,
        command=command,
        args=args,
        dry_run=dry_run,
    )


def attach_all_harnesses(
    *,
    home: Path | None = None,
    bundled_python: Path | None = None,
    executable: str | None = None,
    dry_run: bool = False,
    harnesses: list[str] | None = None,
    catalog_path: Path | None = None,
) -> dict[str, Any]:
    """Detect installed local harnesses from canonical DATA and idempotently attach `xdive` MCP."""
    root = Path.home() if home is None else Path(home)
    command, args = resolve_mcp_command(bundled_python=bundled_python, executable=executable)
    only = {h.strip().lower() for h in harnesses if isinstance(h, str) and h.strip()} if harnesses else None

    catalog = load_harness_catalog_data(catalog_path=catalog_path)
    attached: list[str] = []
    already_attached: list[str] = []
    skipped: list[str] = []
    details: dict[str, dict[str, Any]] = {}

    for item in catalog:
        spec = item.get("mcp_config")
        if not isinstance(spec, dict) or not spec.get("config_path"):
            continue
        harness_id = str(item["id"]).strip().lower()
        aliases = {str(a).strip().lower() for a in (item.get("aliases") or []) if isinstance(a, str)}
        if only is not None:
            if harness_id not in only and not (aliases & only):
                continue
        elif not spec.get("auto_attach", True):
            continue

        info = _attach_from_spec(root, spec, command=command, args=args, dry_run=dry_run)
        status = info.get("status")
        details[harness_id] = info
        if status == "attached":
            attached.append(harness_id)
        elif status == "already_attached":
            already_attached.append(harness_id)
        else:
            skipped.append(harness_id)

    return {
        "ok": True,
        "command": command,
        "args": args,
        "attached": attached,
        "already_attached": already_attached,
        "skipped": skipped,
        "details": details,
        "dry_run": dry_run,
    }


# ------------------------------------------------------------------ Installed Harnesses & Open-In


def _default_apps_dirs(home: Path) -> list[Path]:
    return [Path("/Applications"), home / "Applications", Path("/System/Applications/Utilities")]


def _default_path_env(home: Path, path_env: str | None) -> str:
    if path_env is not None:
        return path_env
    base = os.environ.get("PATH", "")
    extras = [
        *_EXTRA_BIN_DIRS,
        str(home / ".local" / "bin"),
        str(home / ".hermes" / "bin"),
        str(home / ".npm-global" / "bin"),
    ]
    return os.pathsep.join(p for p in [base, *extras] if p)


def _find_app_bundle(bundle_names: list[str], apps_dirs: list[Path]) -> Path | None:
    stems = [name[:-4] if name.lower().endswith(".app") else name for name in bundle_names if name]
    for directory in apps_dirs:
        if not directory.is_dir():
            continue
        for name in bundle_names:
            candidate = directory / name
            if candidate.exists():
                return candidate
        try:
            entries = sorted(directory.iterdir(), key=lambda p: p.name.lower())
        except OSError:
            continue
        for stem in stems:
            prefix = stem.lower() + " "
            for entry in entries:
                ename = entry.name.lower()
                if ename.endswith(".app") and ename.startswith(prefix):
                    return entry
    return None


def _find_installed_terminal(apps_dirs: list[Path], terminal_specs: list[dict[str, Any]]) -> tuple[str, Path] | None:
    for spec in terminal_specs:
        term_id = str(spec["id"]).strip().lower()
        bundles = [str(b) for b in (spec.get("app_bundles") or []) if isinstance(b, str)]
        found = _find_app_bundle(bundles, apps_dirs)
        if found is not None:
            return term_id, found
    return None


def _actor_matches_harness(actor: dict[str, Any] | None, harness_id: str, provider: str) -> bool:
    if not isinstance(actor, dict):
        return False
    ah = str(actor.get("harness_id") or "").strip().lower()
    if ah and ah == harness_id:
        return True
    ap = str(actor.get("provider") or "").strip().lower()
    if ap and (ap == provider or ap == harness_id):
        return True
    aid = str(actor.get("id") or "").strip().lower()
    return harness_id in aid or (bool(provider) and f":{provider}:" in aid)


def list_installed_harnesses(
    *,
    apps_dirs: list[Path] | None = None,
    path_env: str | None = None,
    home: Path | None = None,
    catalog_path: Path | None = None,
    actor: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Return ONLY harnesses actually installed on this machine, reading canonical DATA json."""
    root = Path.home() if home is None else Path(home)
    dirs = _default_apps_dirs(root) if apps_dirs is None else [Path(d) for d in apps_dirs]
    search_path = _default_path_env(root, path_env)
    catalog = load_harness_catalog_data(catalog_path=catalog_path)
    terminal_specs = load_terminal_apps_data(catalog_path=catalog_path)
    terminal = _find_installed_terminal(dirs, terminal_specs)

    installed: list[dict[str, Any]] = []
    for item in catalog:
        hid = str(item["id"]).strip().lower()
        category = str(item.get("category") or "cli").strip().lower()
        if category == "protocol":
            continue
        name = str(item.get("name") or hid).strip()
        binaries = [str(b).strip() for b in (item.get("binaries") or []) if isinstance(b, str) and b.strip()]
        raw_bundles = [str(b).strip() for b in (item.get("app_bundles") or []) if isinstance(b, str) and b.strip()]
        companion_bundles = [
            str(b).strip() for b in (item.get("companion_app_bundles") or []) if isinstance(b, str) and b.strip()
        ]
        all_bundles = [*raw_bundles, *[b for b in companion_bundles if b not in raw_bundles]]

        app_path = _find_app_bundle(all_bundles, dirs) if all_bundles else None
        binary_path: str | None = None
        for binary in binaries:
            found = shutil.which(binary, path=search_path)
            if found:
                binary_path = found
                break

        if app_path is None and binary_path is None:
            continue

        provider = str(item.get("provider") or hid).strip().lower()
        is_host = _actor_matches_harness(actor, hid, provider)
        launch_kind = "app" if (app_path is not None and (category == "ide" or binary_path is None)) else "terminal"

        installed.append(
            {
                "id": hid,
                "name": name,
                "provider": provider,
                "category": category,
                "app_path": str(app_path) if app_path is not None else None,
                "binary_path": binary_path,
                "launch_kind": launch_kind,
                "terminal": terminal[0] if (launch_kind == "terminal" and terminal is not None) else None,
                "is_host": is_host,
                "cli_resume_flag": [str(f) for f in (item.get("cli_resume_flag") or [])],
                "accepts_workspace_arg": bool(item.get("accepts_workspace_arg", False)),
            }
        )

    seen_ids = {h["id"] for h in installed}
    for spec in terminal_specs:
        term_id = str(spec["id"]).strip().lower()
        if term_id in seen_ids:
            continue
        bundles = [str(b) for b in (spec.get("app_bundles") or []) if isinstance(b, str)]
        term_app = _find_app_bundle(bundles, dirs)
        if term_app is None:
            continue
        installed.append(
            {
                "id": term_id,
                "name": str(spec.get("name") or term_id),
                "provider": "local",
                "category": "terminal",
                "app_path": str(term_app),
                "binary_path": None,
                "launch_kind": "terminal",
                "terminal": term_id,
                "is_host": _actor_matches_harness(actor, term_id, "local"),
            }
        )
        seen_ids.add(term_id)

    installed.sort(
        key=lambda h: (
            0 if h["is_host"] else 1,
            1 if h["category"] == "terminal" else 0,
            0 if h["app_path"] else 1,
            h["name"].lower(),
        )
    )
    return {
        "ok": True,
        "harnesses": installed,
        "count": len(installed),
        "terminal": terminal[0] if terminal is not None else None,
    }


def _build_cli_resume_command(
    harness: dict[str, Any],
    actor: dict[str, Any],
    *,
    resume_flags_by_id: dict[str, list[str]] | None = None,
) -> str:
    binary = harness.get("binary_path") or harness["id"]
    parts = [shlex.quote(str(binary))]
    session_id = str(actor.get("session_id") or "").strip()
    if session_id:
        flags = harness.get("cli_resume_flag")
        if flags is None and resume_flags_by_id:
            flags = resume_flags_by_id.get(str(harness["id"]).lower(), [])
        if flags:
            parts.extend(str(f) for f in flags)
            parts.append(shlex.quote(session_id))
    cmd = " ".join(parts)
    cwd = str(actor.get("cwd") or "").strip()
    if cwd and Path(cwd).is_dir():
        cmd = f"cd {shlex.quote(cwd)} && {cmd}"
    return cmd


def _default_launcher(argv: list[str]) -> None:
    subprocess.Popen(
        argv,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )


def _write_launch_command(shell_command: str) -> str:
    """Write a 0700 executable .command script so Terminal/iTerm opens it natively via LaunchServices."""
    launch_dir = Path.home() / ".xdive" / "launch"
    launch_dir.mkdir(parents=True, exist_ok=True)
    fd, path = tempfile.mkstemp(prefix="xdive-open-", suffix=".command", dir=str(launch_dir))
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write("#!/bin/zsh\n")
        fh.write(shell_command + "\n")
    os.chmod(path, 0o700)
    return path


def _terminal_argv(term_id: str, app_path: str, shell_command: str | None, valid_cwd: str) -> list[str]:
    if term_id == "iterm":
        return ["open", "-a", app_path or "iTerm", _write_launch_command(shell_command)] if shell_command else ["open", "-a", app_path or "iTerm"]
    if term_id == "ghostty":
        return ["open", "-a", app_path or "Ghostty", "--args", "-e", "/bin/zsh", "-lc", shell_command] if shell_command else ["open", "-a", app_path or "Ghostty"]
    if term_id == "warp":
        argv = ["open", "-a", app_path or "Warp"]
        if valid_cwd:
            argv.append(valid_cwd)
        return argv
    if term_id == "wezterm":
        if shell_command:
            argv = ["open", "-a", app_path or "WezTerm", "--args", "start"]
            if valid_cwd:
                argv.extend(["--cwd", valid_cwd])
            argv.extend(["--", "/bin/zsh", "-lc", shell_command])
            return argv
        argv = ["open", "-a", app_path or "WezTerm"]
        if valid_cwd:
            argv.append(valid_cwd)
        return argv
    if term_id == "kitty":
        return ["open", "-a", app_path or "kitty", "--args", "/bin/zsh", "-lc", shell_command] if shell_command else ["open", "-a", app_path or "kitty"]
    return ["open", "-a", app_path or "Terminal", _write_launch_command(shell_command)] if shell_command else ["open", "-a", app_path or "Terminal"]


def open_actor_in_harness(
    actor: dict[str, Any],
    harness_id: str,
    *,
    installed: list[dict[str, Any]] | None = None,
    apps_dirs: list[Path] | None = None,
    path_env: str | None = None,
    home: Path | None = None,
    catalog_path: Path | None = None,
    launcher: Callable[[list[str]], Any] | None = None,
    dry_run: bool = False,
) -> dict[str, Any]:
    """Open/focus `actor` inside an installed harness app or resume its CLI session in Terminal."""
    wanted = (harness_id or "").strip().lower()
    if not wanted:
        raise ValueError("actor_open_in requires harness_id")

    root = Path.home() if home is None else Path(home)
    dirs = _default_apps_dirs(root) if apps_dirs is None else [Path(d) for d in apps_dirs]
    catalog = load_harness_catalog_data(catalog_path=catalog_path)
    terminal_specs = load_terminal_apps_data(catalog_path=catalog_path)
    terminal_ids = {str(s["id"]).strip().lower() for s in terminal_specs}
    resume_flags_by_id = {
        str(item["id"]).strip().lower(): [str(f) for f in (item.get("cli_resume_flag") or [])]
        for item in catalog
    }
    workspace_arg_ids = {
        str(item["id"]).strip().lower()
        for item in catalog
        if item.get("accepts_workspace_arg")
    }

    harnesses = (
        installed
        if installed is not None
        else list_installed_harnesses(
            apps_dirs=dirs,
            path_env=path_env,
            home=root,
            catalog_path=catalog_path,
            actor=actor,
        )["harnesses"]
    )
    harness = next((h for h in harnesses if str(h.get("id") or "").lower() == wanted), None)
    if harness is None:
        raise ValueError(f"harness {harness_id!r} is not installed on this computer")

    launch_kind = str(harness.get("launch_kind") or ("app" if harness.get("app_path") else "terminal"))
    shell_command: str | None = None
    cwd = str(actor.get("cwd") or "").strip()
    valid_cwd = cwd if (cwd and Path(cwd).is_dir()) else ""

    if harness.get("category") == "terminal" or harness["id"] in terminal_ids:
        host_cli = next(
            (
                h
                for h in harnesses
                if h.get("category") != "terminal"
                and h.get("binary_path")
                and _actor_matches_harness(actor, str(h.get("id") or ""), str(h.get("provider") or ""))
            ),
            None,
        )
        if host_cli is not None:
            shell_command = _build_cli_resume_command(host_cli, actor, resume_flags_by_id=resume_flags_by_id)
        elif valid_cwd:
            shell_command = f"cd {shlex.quote(valid_cwd)}"
        argv = _terminal_argv(str(harness["id"]).lower(), str(harness.get("app_path") or ""), shell_command, valid_cwd)
    elif launch_kind == "app" and harness.get("app_path"):
        argv = ["open", "-a", str(harness["app_path"])]
        if (harness.get("accepts_workspace_arg") or harness["id"] in workspace_arg_ids) and valid_cwd:
            argv.append(valid_cwd)
    else:
        shell_command = _build_cli_resume_command(harness, actor, resume_flags_by_id=resume_flags_by_id)
        terminal = _find_installed_terminal(dirs, terminal_specs)
        term_id = terminal[0] if terminal is not None else "terminal"
        term_app = str(terminal[1]) if terminal is not None else ""
        argv = _terminal_argv(term_id, term_app, shell_command, valid_cwd)

    if not dry_run:
        (launcher or _default_launcher)(argv)

    return {
        "ok": True,
        "actor_id": str(actor.get("id") or ""),
        "actor_name": str(actor.get("name") or ""),
        "harness_id": harness["id"],
        "harness_name": harness["name"],
        "launch_kind": launch_kind,
        "argv": argv,
        "shell_command": shell_command,
        "dry_run": dry_run,
    }
