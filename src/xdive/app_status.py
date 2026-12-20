"""Thin L101 glue delegating `xdive.app` readiness & permission diagnostics to Rust `xdive-daemon`.

Single authority: `crates/xdive-daemon/src/app_status.rs` (`libxdive_daemon.dylib`).
"""

from __future__ import annotations

from pathlib import Path

from ._budag import rust_daemon_op

STATUS_FILE = Path("Library/Application Support/xdive/readiness.json")
APP_PLACES = (Path("/Applications/xdive.app"), Path("Applications/xdive.app"))
SETTINGS = "System Settings > Privacy & Security"


def status_path(home: Path | None = None) -> Path:
    return (home or Path.home()) / STATUS_FILE


def installed_app(home: Path | None = None) -> Path | None:
    """xdive.app in /Applications or ~/Applications, else None."""
    out = rust_daemon_op(
        "app_status_installed_app",
        home=str(home or Path.home()),
        app_places=[str(p) for p in APP_PLACES],
    )
    return Path(out["app_path"]) if out.get("app_path") else None


def read_status(path: Path) -> dict | None:
    """The app's last check, or None when missing or not readable as one."""
    return rust_daemon_op("app_status_read", path=str(path)).get("status")


def _age(checked_at: str, now: float) -> str:
    return str(rust_daemon_op("app_status_age", checked_at=checked_at, now=now)["age"])


def report(status: dict | None, app: Path | None, now: float | None = None) -> tuple[list[str], list[str]]:
    """(lines to print, fixes) for xdive.app's own permissions."""
    out = rust_daemon_op(
        "app_status_report",
        status=status,
        app=str(app) if app is not None else None,
        now=now,
    )
    return list(out["lines"]), list(out["fixes"])


def check(home: Path | None = None, now: float | None = None) -> tuple[list[str], list[str], bool]:
    """(lines, fixes, the app is installed or has recorded a check)."""
    out = rust_daemon_op(
        "app_status_check",
        home=str(home or Path.home()),
        app_places=[str(p) for p in APP_PLACES],
        now=now,
    )
    return list(out["lines"]), list(out["fixes"]), bool(out["has_app"])
