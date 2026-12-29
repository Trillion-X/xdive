"""scripts/stage-tool-data.sh: a page that loads a file the app doesn't get stops the build. The app's own tests can't
notice, because they read tools/ itself."""

from __future__ import annotations

import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = (ROOT / "scripts" / "stage-tool-data.sh").read_text()


def pack(tmp_path: Path, script: str) -> subprocess.CompletedProcess[str]:
    """The script as it would run in a checkout where it says this."""
    (tmp_path / "scripts").mkdir()
    (tmp_path / "scripts" / "stage-tool-data.sh").write_text(script)
    for part in ("tools", "crates", "app"):
        (tmp_path / part).symlink_to(ROOT / part)
    (tmp_path / "xdive.app").mkdir()
    return subprocess.run(
        ["bash", tmp_path / "scripts/stage-tool-data.sh", tmp_path / "xdive.app"], capture_output=True, text=True
    )


def test_everything_a_packed_page_loads_is_packed(tmp_path):
    done = pack(tmp_path, SCRIPT)
    assert (done.returncode, done.stderr) == (0, "")
    assert (tmp_path / "xdive.app/Contents/Resources/brain/tools/play-moments/do-work/takes.mjs").exists()


def test_a_page_whose_file_is_not_packed_stops_the_build(tmp_path):
    without = SCRIPT.replace("do-work/{moments,takes}.mjs", "do-work/moments.mjs")
    assert without != SCRIPT
    done = pack(tmp_path, without)
    assert done.returncode == 1
    assert "tools/play-moments/show/stage.mjs loads ../do-work/takes.mjs" in done.stderr
