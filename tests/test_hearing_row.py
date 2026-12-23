"""The hearing model comes from the answer route row (audio/hearing_row.py). Nothing here downloads a model."""

import json
from pathlib import Path

import pytest

from xdive.audio.hearing_row import HearingError, _to_16k, entries


def _routes(path: Path, hearing=None) -> str:
    row = {"turn": {"model": "x"}}
    if hearing is not None:
        row["hearing"] = hearing
    path.write_text(json.dumps({"answer-a-persons-message": row}), encoding="utf-8")
    return str(path)


def test_the_row_names_the_model_and_refuses_a_row_without_one(tmp_path):
    with pytest.raises(HearingError, match="hearing list"):
        entries(_routes(tmp_path / "routes.json"))


def test_the_row_entries_are_read_in_order_with_runner_model_and_revision(tmp_path):
    h = {"runner": "parakeet-mlx", "model": "mlx-community/parakeet-tdt-0.6b-v3", "revision": "abc"}
    assert entries(_routes(tmp_path / "routes.json", [h])) == [h]


def test_the_resample_gives_16k_samples():
    assert len(_to_16k(b"\x00\x00" * 480, 24000)) == 320
