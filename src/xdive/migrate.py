"""Thin L101 glue delegating idempotent folder & home directory migration to Rust `xdive-daemon`.

Single authority: `crates/xdive-daemon/src/hub_ops.rs` (`libxdive_daemon.dylib`).
"""

from __future__ import annotations

import sys
from pathlib import Path

from ._budag import rust_daemon_op


def migrate_folder(old: Path, new: Path, *, mode: int | None = None) -> bool:
    """Move `old` to `new` once when `old` exists and `new` does not. Never overwrites `new`."""
    return bool(
        rust_daemon_op(
            "migrate_folder",
            old=str(old),
            new=str(new),
            mode=mode,
            platform=sys.platform,
        )["moved"]
    )


def migrate_home_dirs(home: Path | None = None) -> dict[str, bool]:
    """Ensure xdive home data directories exist cleanly."""
    base = home or Path.home()
    return dict(rust_daemon_op("migrate_home_dirs", home=str(base), platform=sys.platform)["moved"])
