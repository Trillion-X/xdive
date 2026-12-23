"""Silent words: the copied tool's take answer becomes task text only when it is accepted.

The node run is a stand-in here (a recorded answer); the real recognizer is tested in the copied tool's own tests
(tools/read-silently-mouthed-words-from-headphone-motion/test), and a live take needs AirPods in the ears.
"""

from __future__ import annotations

import json
import subprocess
from types import SimpleNamespace

import pytest

from xdive.audio import silent_words
from xdive.audio.silent_words import SilentWordsFailed, read_silent_words


def answering(answer: dict | None, stderr: str = ""):
    seen = {}

    def run(argv, *, input, capture_output, text, timeout):
        seen["argv"], seen["request"], seen["timeout"] = argv, json.loads(input), timeout
        return SimpleNamespace(stdout="" if answer is None else json.dumps(answer) + "\n", stderr=stderr, returncode=0)

    return run, seen


@pytest.fixture
def model(tmp_path):
    path = tmp_path / "model.json"
    path.write_text(json.dumps({"kind": "dtw-knn", "v": 1}))
    return path


def test_accepted_words_come_back_and_the_take_is_asked_for_with_the_model(model):
    run, seen = answering(
        {
            "take": {"samples": []},
            "status": {},
            "reading": {"words": "open my calendar", "label": "calendar", "confidence": 0.93, "accepted": True},
        }
    )
    assert read_silent_words(model, 2.5, node="node", run=run) == "open my calendar"
    assert seen["argv"][:3] == ["node", "--input-type=module", "-e"]
    assert seen["argv"][-1] == str(silent_words.RECORDER)
    assert seen["request"] == {"seconds": 2.5, "model": {"kind": "dtw-knn", "v": 1}}
    assert seen["timeout"] == 62.5


def test_a_take_not_sure_enough_is_never_a_task(model):
    run, _ = answering({"reading": {"words": "", "label": "none", "confidence": 0.4, "accepted": False}})
    with pytest.raises(SilentWordsFailed, match="no words sure enough to act on .*'none' at 0.40"):
        read_silent_words(model, node="node", run=run)


def test_the_tools_refusal_is_said_and_a_missing_package_names_its_setup(model):
    run, _ = answering({"error": "no headphone motion arrived in 5 s", "status": {}})
    with pytest.raises(SilentWordsFailed, match="no headphone motion arrived"):
        read_silent_words(model, node="node", run=run)
    run, _ = answering({"error": "Cannot find package '@noble/hashes'"})
    with pytest.raises(SilentWordsFailed, match="npm ci --prefix tools/content-identity"):
        read_silent_words(model, node="node", run=run)
    run, _ = answering(None, stderr="SyntaxError")
    with pytest.raises(SilentWordsFailed, match="answered nothing: SyntaxError"):
        read_silent_words(model, node="node", run=run)


def test_an_unreadable_model_is_refused_before_anything_runs(tmp_path):
    def never(*_, **__):
        raise AssertionError("ran")

    with pytest.raises(SilentWordsFailed, match="could not read the silent-words model"):
        read_silent_words(tmp_path / "missing.json", node="node", run=never)


def test_the_copied_tool_is_where_the_module_looks():
    assert silent_words.RECORDER.exists(), silent_words.RECORDER


def test_the_runner_loads_the_copied_recorder_with_real_node():
    node = __import__("shutil").which("node")
    if not node:
        pytest.skip("needs node")
    done = subprocess.run(
        [node, "--input-type=module", "-e", silent_words.RUNNER, str(silent_words.RECORDER)],
        input=json.dumps({"seconds": 99}),
        capture_output=True,
        text=True,
        timeout=60,
    )
    answer = json.loads(done.stdout.strip().splitlines()[-1])
    # The recorder loaded and refused the out-of-bounds request before building or running anything; without the
    # content-identity packages installed it says which package is missing instead.
    assert "seconds must be from 0.5 to 20" in answer["error"] or "@noble/hashes" in answer["error"]
