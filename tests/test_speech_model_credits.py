"""Every speech model xdive downloads is credited in the licences that ship with the app."""

import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def test_every_downloaded_model_is_credited():
    credits = (ROOT / "app/licences/speech-models.txt").read_text(encoding="utf-8")
    shelf = json.loads((ROOT / "app/Sources/XdiveRoomKit/Resources/shelf.json").read_text(encoding="utf-8"))
    repos = set(re.findall(r"huggingface\.co/([\w.-]+/[\w.-]+)/resolve", json.dumps(shelf["downloads"])))
    assert len(repos) >= 5
    assert not [r for r in sorted(repos) if f"huggingface.co/{r}" not in credits]


def test_the_credits_ship_with_the_app():
    assert "app/licences/speech-models.txt" in (ROOT / "scripts/build_dmg.sh").read_text(encoding="utf-8")
