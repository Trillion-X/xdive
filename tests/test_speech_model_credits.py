"""Every speech model xdive downloads is credited in the licences that ship with the app."""

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def test_every_downloaded_model_is_credited():
    credits = (ROOT / "app/licences/speech-models.txt").read_text(encoding="utf-8")
    lists = ("tools/talk-to-my-ais-by-voice/read-data/voice-model-files.json",)
    repos = {
        r
        for p in lists
        for r in re.findall(r"huggingface\.co/([\w.-]+/[\w.-]+)/resolve", (ROOT / p).read_text(encoding="utf-8"))
    }
    assert len(repos) >= 5
    assert not [r for r in sorted(repos) if f"huggingface.co/{r}" not in credits]


def test_the_credits_ship_with_the_app():
    assert "app/licences/speech-models.txt" in (ROOT / "scripts/build_dmg.sh").read_text(encoding="utf-8")
