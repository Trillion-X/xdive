"""Thin L101 glue delegating OS-specific CLI platform specs & diagnostic hints to Rust `xdive-daemon`.

Single authority: `crates/xdive-daemon/src/platform.rs` (`libxdive_daemon.dylib`).
"""

from __future__ import annotations

import sys
from collections.abc import Callable
from dataclasses import dataclass
from typing import Any

from ._budag import rust_daemon_op


@dataclass(frozen=True)
class CliPlatformAdapter:
    """Thin OS adapter populated from native Rust `xdive-daemon` platform specs."""

    name: str
    display_unit: str
    brain_start_hint: str
    live_requires_tap_message: str | None
    supports_ax_chain: bool
    supports_app_bundle: bool
    supports_app_selection: bool
    _no_model_fix: str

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
        return check_fn() if self.supports_app_bundle else ([], [], False)

    def app_selection(
        self,
        selection_fn: Callable[[], tuple[str | None, bool | None]],
    ) -> tuple[str | None, bool | None]:
        return selection_fn() if self.supports_app_selection else (None, None)

    def ax_chain(self, chain_fn: Any) -> Any:
        return chain_fn if self.supports_ax_chain else None

    def no_model_fix(self) -> str:
        return self._no_model_fix

    def missing_key_note(self, provider: str, env: str) -> str:
        return str(
            rust_daemon_op(
                "cli_platform_missing_key_note",
                platform=self.name,
                provider=provider,
                env=env,
            )["note"]
        )

    def port_in_use_command(self, port: int) -> str:
        return str(
            rust_daemon_op(
                "cli_platform_port_in_use_command",
                platform=self.name,
                port=int(port),
            )["command"]
        )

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


def adapter_for(platform: str | None = None) -> CliPlatformAdapter:
    """Return the platform adapter for `platform` (defaults to `sys.platform`) via Rust `xdive-daemon`."""
    p = sys.platform if platform is None else platform
    spec = rust_daemon_op("cli_platform_adapter", platform=p)
    return CliPlatformAdapter(
        name=str(spec["name"]),
        display_unit=str(spec["display_unit"]),
        brain_start_hint=str(spec["brain_start_hint"]),
        live_requires_tap_message=spec.get("live_requires_tap_message"),
        supports_ax_chain=bool(spec["supports_ax_chain"]),
        supports_app_bundle=bool(spec["supports_app_bundle"]),
        supports_app_selection=bool(spec["supports_app_selection"]),
        _no_model_fix=str(spec["no_model_fix"]),
    )


__all__ = ["CliPlatformAdapter", "adapter_for"]
