import hashlib
import runpy
import zipfile
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]


def test_both_builds_stage_before_signing():
    for script, sign in (("app/scripts/bundle.sh", 'sign_code "$lib"'),
                         ("scripts/build_dmg.sh", '"$HELPER" sign')):
        body = (ROOT / script).read_text()
        assert body.index("stage_voice_runtime.py") < body.index(sign)


def test_offline_and_corrupt_cache(tmp_path):
    stage = runpy.run_path(str(ROOT / "scripts/stage_voice_runtime.py"))["stage"]
    archive = tmp_path / "package.zip"
    with zipfile.ZipFile(archive, "w") as f:
        f.writestr("a/lib.dylib", b"library")
    row = dict(url="https://example.invalid/package.zip", member="a/lib.dylib",
               sha256=hashlib.sha256(archive.read_bytes()).hexdigest(),
               library_sha256=hashlib.sha256(b"library").hexdigest())
    dest = tmp_path / "Frameworks"
    stage(row, tmp_path, dest)
    assert (dest / "lib.dylib").read_bytes() == b"library"
    with pytest.raises(ValueError):
        stage(dict(row, library_sha256="0" * 64), tmp_path, dest)
    archive.write_bytes(b"bad")
    with pytest.raises(ValueError):
        stage(row, tmp_path, dest)
