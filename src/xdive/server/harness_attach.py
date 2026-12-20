"""Thin L101 glue delegating harness auto-attach, 1-line invites, discovery & open-in to Rust `xdive-daemon`.

Single authority: `crates/xdive-daemon/src/harness_attach.rs` (`libxdive_daemon.dylib`),
backed by canonical DATA `tools/route-model-calls/read-data/agent-harnesses.json`.
"""

from __future__ import annotations

import sys
from collections.abc import Callable
from pathlib import Path
from typing import Any

from .. import tools_root
from .._budag import rust_daemon_op

BUNDLED_APP_PYTHON = Path("/Applications/xdive.app/Contents/Resources/brain/python/bin/python3")
MCP_ARGS: tuple[str, ...] = ("-I", "-B", "-m", "xdive.cli", "mcp")
SERVER_NAME = "xdive"


def _tools_roots() -> list[str]:
    return [str(tools_root.root())]


def resolve_mcp_command(
    *,
    bundled_python: Path | None = None,
    executable: str | None = None,
) -> tuple[str, list[str]]:
    """Return `(command, args)` for running `xdive.cli mcp`."""
    out = rust_daemon_op(
        "harness_resolve_mcp_command",
        bundled_python=str(bundled_python) if bundled_python is not None else str(BUNDLED_APP_PYTHON),
        executable=str(executable or sys.executable),
    )
    return str(out["command"]), list(out["args"])


def invite_chat_line(port: int = 8765) -> str:
    """Single-line invite prompt that any chat or agent can follow to join the live xdive call."""
    return str(invite_chat_payload(port=port)["line"])


def invite_chat_payload(port: int = 8765) -> dict[str, Any]:
    """Structured control-socket response for `op: "invite_chat_line"`."""
    return rust_daemon_op("harness_invite_chat_payload", port=int(port))


def harness_catalog_path(*, catalog_path: Path | None = None) -> Path:
    """Resolve canonical `tools/route-model-calls/read-data/agent-harnesses.json`."""
    try:
        out = rust_daemon_op(
            "harness_catalog_path",
            catalog_path=str(catalog_path) if catalog_path is not None else None,
            tools_roots=_tools_roots(),
        )
    except ValueError as exc:
        raise FileNotFoundError(str(exc)) from exc
    return Path(out["path"])


def load_harness_catalog_data(*, catalog_path: Path | None = None) -> list[dict[str, Any]]:
    """Load canonical harness catalog entries directly from DATA json via Rust."""
    out = rust_daemon_op(
        "harness_catalog_data",
        catalog_path=str(catalog_path) if catalog_path is not None else None,
        tools_roots=_tools_roots(),
    )
    return list(out["harnesses"])


def load_terminal_apps_data(*, catalog_path: Path | None = None) -> list[dict[str, Any]]:
    """Load canonical terminal app specs directly from DATA json via Rust."""
    out = rust_daemon_op(
        "harness_terminal_apps_data",
        catalog_path=str(catalog_path) if catalog_path is not None else None,
        tools_roots=_tools_roots(),
    )
    return list(out["terminal_apps"])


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
    return rust_daemon_op(
        "harness_attach_all",
        home=str(home) if home is not None else None,
        bundled_python=str(bundled_python) if bundled_python is not None else str(BUNDLED_APP_PYTHON),
        executable=str(executable or sys.executable),
        dry_run=bool(dry_run),
        harnesses=list(harnesses) if harnesses is not None else None,
        catalog_path=str(catalog_path) if catalog_path is not None else None,
        tools_roots=_tools_roots(),
    )


def list_installed_harnesses(
    *,
    apps_dirs: list[Path] | None = None,
    path_env: str | None = None,
    home: Path | None = None,
    catalog_path: Path | None = None,
    actor: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Return ONLY harnesses actually installed on this machine, reading canonical DATA json."""
    return rust_daemon_op(
        "harness_list_installed",
        apps_dirs=[str(d) for d in apps_dirs] if apps_dirs is not None else None,
        path_env=path_env,
        home=str(home) if home is not None else None,
        catalog_path=str(catalog_path) if catalog_path is not None else None,
        actor=actor,
        tools_roots=_tools_roots(),
    )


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
    res = rust_daemon_op(
        "harness_open_actor_in",
        actor=actor,
        harness_id=harness_id,
        installed=installed,
        apps_dirs=[str(d) for d in apps_dirs] if apps_dirs is not None else None,
        path_env=path_env,
        home=str(home) if home is not None else None,
        catalog_path=str(catalog_path) if catalog_path is not None else None,
        dry_run=bool(dry_run),
        launch=(launcher is None and not dry_run),
        tools_roots=_tools_roots(),
    )
    if not dry_run and launcher is not None:
        launcher(list(res["argv"]))
    return res
