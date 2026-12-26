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


def test_voice_labels_and_spoken_identity():
    import json
    tools = ROOT / "tools"
    engines = json.loads((tools / "talk-to-my-ais-by-voice/read-data/voice-engines.json").read_text())
    for engine in engines["engines"]:
        if "system_prompt" in engine:
            assert "{name}" in engine["system_prompt"]
    for path in [ROOT / "crates/xdive-daemon/src/profiles.rs",
                 tools / "person-profile/read-data/profile-schema.json",
                 tools / "route-model-calls/do-work/rust/src/errors.rs"]:
        assert "local voice" not in path.read_text().lower()
    tiers = json.loads((tools / "give-each-ai-a-name-and-voice/read-data/voice-tiers.json").read_text())
    assert "local voice" not in tiers["refusal_message"].lower()
