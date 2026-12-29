"""Stage the pinned Apple silicon runtime before signing nested code."""

import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path


def verify(stream, expected):
    digest = hashlib.sha256()
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(chunk)
    if digest.hexdigest() != expected:
        raise ValueError(f"Wrong SHA-256 for {stream.name}")


def stage(row, cache, dest):
    archive = cache / Path(row["url"]).name
    if not archive.exists():
        cache.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=cache) as scratch:
            partial = Path(scratch) / archive.name
            subprocess.run(
                ["curl", "-fsSL", "--proto", "=https", "--retry", "2", "-o", str(partial), row["url"]], check=True
            )
            with partial.open("rb") as stream:
                verify(stream, row["sha256"])
            partial.replace(archive)
    with archive.open("rb") as source:
        verify(source, row["sha256"])
        with zipfile.ZipFile(source) as package, package.open(row["member"]) as lib:
            dest.mkdir(parents=True, exist_ok=True)
            with tempfile.TemporaryDirectory(dir=dest) as scratch:
                output = Path(scratch) / Path(lib.name).name
                with output.open("wb") as target:
                    shutil.copyfileobj(lib, target)
                with output.open("rb") as target:
                    verify(target, row["library_sha256"])
                output.chmod(0o755)
                output.replace(dest / output.name)


if __name__ == "__main__":
    root = Path(__file__).resolve().parent
    contents = Path(sys.argv[1]) / "Contents"
    cache = Path.home() / "Library/Caches/xdive-voice-runtime"
    rows = json.loads((root / "voice-runtime.lock.json").read_text())
    if len(rows) != 2:
        raise ValueError("Expected both voice runtime libraries")
    for row in rows:
        stage(row, cache, contents / "Frameworks")
    licences = contents / "Resources/licences"
    licences.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(root.parent / "app/licences/LiteRT.txt", licences / "LiteRT.txt")
