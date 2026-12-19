"""OS-specific CLI platform adapter so `xdive.cli` stays OS-agnostic."""

from __future__ import annotations

import sys
from collections.abc import Callable
from dataclasses import dataclass
from typing import Any


@dataclass(frozen=True)
class CliPlatformAdapter:
    """Encapsulates OS-specific display units, permissions, hints, and host queries."""

    name: str
    display_unit: str
    brain_start_hint: str
    live_requires_tap_message: str | None
    supports_ax_chain: bool
    supports_app_bundle: bool
    supports_app_selection: bool

    def perm_checks(
        self,
        macos_fn: Callable[[], list[tuple[str, str, str]]],
        windows_fn: Callable[[], list[tuple[str, str, str]]],
    ) -> list[tuple[str, str, str]]:
        return windows_fn() if self.name == "win32" else macos_fn()

    def app_status_check(
        self,
        check_fn: Callable[[], tuple[list[str], list[str], bool]],
    ) -> tuple[list[str], list[str], bool]:
        if not self.supports_app_bundle:
            return [], [], False
        return check_fn()

    def app_selection(
        self,
        selection_fn: Callable[[], tuple[str | None, bool | None]],
    ) -> tuple[str | None, bool | None]:
        if not self.supports_app_selection:
            return None, None
        return selection_fn()

    def ax_chain(self, chain_fn: Any) -> Any:
        return chain_fn if self.supports_ax_chain else None

    def no_model_fix(self) -> str:
        if self.name == "win32":
            return (
                "No model is reachable. Set $env:OPENROUTER_API_KEY in PowerShell or start Ollama. "
                "For an offline demo run xdive run --provider fake:demo --text hi"
            )
        return (
            "No model is reachable: no API key in the environment and no local server running. Pick one: "
            "export OPENROUTER_API_KEY=... (one key, many models), start Ollama (ollama serve), or "
            "use your ChatGPT plan: install the Codex CLI, run codex login, then --provider chatgpt:. "
            "Using the app instead? Paste the key in xdive.app > Settings > Models; the app hands it "
            "only to the brain it starts, not to this terminal. To try it with no model at all: "
            "xdive run --provider fake:demo --text hi"
        )

    def missing_key_note(self, provider: str, env: str) -> str:
        if self.name == "win32":
            return (
                f"model {provider} needs {env}, which is not set. Tasks will fail until you add "
                f"{env} to your user environment variables and restart both the brain and xdive, "
                "or pick another model."
            )
        note = (
            f"model {provider} needs {env}, which is not set: tasks will fail until you export "
            f"{env}=... before starting this brain, or pick another model."
        )
        if self.supports_app_bundle:
            note += " Keys saved in xdive.app reach only the brain the app starts"
        return note

    def port_in_use_command(self, port: int) -> str:
        if self.name == "win32":
            return f"netstat -ano | findstr :{port}"
        return f"lsof -i :{port}"

    def running_apps(self) -> list[tuple[str, str]]:
        """(bundle file name, name macOS shows) for each running app; empty off macOS or without AppKit."""
        if not self.supports_app_bundle:
            return []
        try:
            from AppKit import NSWorkspace
        except Exception:
            return []
        out: list[tuple[str, str]] = []
        for running in NSWorkspace.sharedWorkspace().runningApplications():
            shown, url = running.localizedName(), running.bundleURL()
            if shown and url is not None:
                out.append((str(url.lastPathComponent()), str(shown)))
        return out


_WINDOWS = CliPlatformAdapter(
    name="win32",
    display_unit="px",
    brain_start_hint="start with xdive serve",
    live_requires_tap_message="Windows live input requires the Esc and user-input hooks. Remove --no-tap.",
    supports_ax_chain=False,
    supports_app_bundle=False,
    supports_app_selection=False,
)

_MACOS = CliPlatformAdapter(
    name="darwin",
    display_unit="pt",
    brain_start_hint="xdive.app starts one by itself; by hand: xdive serve",
    live_requires_tap_message=None,
    supports_ax_chain=True,
    supports_app_bundle=True,
    supports_app_selection=True,
)

_POSIX = CliPlatformAdapter(
    name="posix",
    display_unit="pt",
    brain_start_hint="xdive.app starts one by itself; by hand: xdive serve",
    live_requires_tap_message=None,
    supports_ax_chain=True,
    supports_app_bundle=False,
    supports_app_selection=True,
)


def adapter_for(platform: str | None = None) -> CliPlatformAdapter:
    """Return the platform adapter for `platform` (defaults to `sys.platform`)."""
    p = sys.platform if platform is None else platform
    if p == "win32":
        return _WINDOWS
    if p == "darwin":
        return _MACOS
    return _POSIX


__all__ = ["CliPlatformAdapter", "adapter_for"]
