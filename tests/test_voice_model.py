"""The voice model: its pin is the tool's data row, it is fetched like the speech models (hash-checked, never half-written),
and the voice gate is off, with the command in its log line, until the file is installed."""

import json
import subprocess
import sys
from importlib.resources import files
from pathlib import Path

import httpx
import pytest

from xdive.audio import local_speech, voice_model
from xdive.audio import voice_gate


def test_the_package_pin_matches_the_tools_data_row():
    tool_row = Path(voice_gate.TOOL) / "read-data" / "voice-model.json"
    if not tool_row.is_file():
        pytest.skip("the tool folder is not in this tree (a built app)")
    assert json.loads(files("xdive").joinpath("voice-model.json").read_text(encoding="utf-8")) == json.loads(
        tool_row.read_text(encoding="utf-8")
    )


def test_the_pin_is_pinned_and_licensed():
    m = voice_model.model()
    ((name, (remote, size, sha)),) = m.files.items()
    assert len(m.revision) == 40 and len(sha) == 64 and size == 26530309
    assert (name, remote) == ("voxceleb_resnet34_LM.onnx", "voxceleb_resnet34_LM.onnx")
    assert (
        json.loads(files("xdive").joinpath("voice-model.json").read_text(encoding="utf-8"))["rows"]["onnx"]["licence"]
        == "cc-by-4.0"
    )


def test_importing_the_gate_with_no_tools_folder_starts_the_brain(tmp_path):
    """Importing the gate and its model row works cleanly without know-who-is-in-this."""
    repo_src = Path(__file__).resolve().parents[1] / "src"
    out = subprocess.run(
        [
            sys.executable,
            "-B",
            "-c",
            "import xdive.audio.voice_gate, xdive.audio.voice_model as v; print(v.model().revision)",
        ],
        capture_output=True,
        text=True,
        cwd=tmp_path,
        env={"PYTHONPATH": str(repo_src), "XDIVE_MODELS_DIR": str(tmp_path / "models"), "PATH": "/usr/bin:/bin"},
    )
    assert out.returncode == 0, out.stderr[-800:]
    assert len(out.stdout.strip()) == 40


def test_without_the_tools_folder_the_gate_is_off_with_one_line(tmp_path):
    repo_src = Path(__file__).resolve().parents[1] / "src"
    code = (
        "from pathlib import Path\n"
        "from xdive.audio import voice_gate\n"
        "voice_gate.TOOL = Path('/nonexistent/know-who-is-in-this')\n"
        "lines = []\n"
        "gate = voice_gate.VoiceGate(lines.append)\n"
        "assert gate.start(b'\\x00\\x00' * 2400) is None\n"
        "assert gate.start(b'\\x00\\x00' * 2400) is None\n"
        "print(len(lines), lines[0][:60])\n"
    )
    out = subprocess.run(
        [sys.executable, "-B", "-c", code],
        capture_output=True,
        text=True,
        cwd=tmp_path,
        env={"PYTHONPATH": str(repo_src), "XDIVE_MODELS_DIR": str(tmp_path / "models"), "PATH": "/usr/bin:/bin"},
    )
    assert out.returncode == 0, out.stderr[-800:]
    assert out.stdout.startswith("1 voice gate off")


def test_not_installed_until_the_file_is_there(tmp_path, monkeypatch):
    monkeypatch.setenv("XDIVE_MODELS_DIR", str(tmp_path))
    assert not voice_model.installed()
    assert voice_model.folder() == tmp_path / voice_model.model().folder


def test_a_download_with_the_wrong_hash_is_refused_and_nothing_appears(tmp_path):
    payload = b"not the model"
    model = local_speech.LocalModel(
        "tiny-voice", "org/tiny", "a" * 40, {"m.onnx": ("m.onnx", len(payload), "0" * 64)}, "", ""
    )
    client = httpx.Client(transport=httpx.MockTransport(lambda request: httpx.Response(200, content=payload)))
    with pytest.raises(local_speech.LocalSpeechError, match="not the expected one"):
        local_speech.fetch(model, tmp_path / "tiny", http=client)
    assert not (tmp_path / "tiny" / "m.onnx").exists()
    assert not local_speech.present(model, tmp_path / "tiny")


def test_the_gate_is_off_and_says_the_command_while_the_model_is_missing(tmp_path, monkeypatch):
    import json as _json

    monkeypatch.setenv("XDIVE_MODELS_DIR", str(tmp_path))
    prints = tmp_path / "voice-print.json"
    prints.write_text(_json.dumps({"me": {"person": "me", "me": True, "samples": [[1.0, 0.0]]}}), encoding="utf-8")
    monkeypatch.setattr(voice_gate, "PRINTS", prints)
    lines = []
    gate = voice_gate.VoiceGate(lines.append)
    assert gate.start(b"\x00\x00" * 2400) is None
    assert len(lines) == 1 and "xdive voice-model install" in lines[0]


def test_the_brain_tool_list_matches_files_in_the_tree():
    """Every pattern in brain_tools.json names at least one file of its copied tool (the build fails otherwise)."""
    import os

    from xdive import tools_root

    rows = json.loads(files("xdive").joinpath("brain_tools.json").read_text(encoding="utf-8"))["tools"]
    if not tools_root.root().is_dir() or not (tools_root.root() / "know-who-is-in-this").is_dir():
        pytest.skip("the copied tools are not in this tree")
    reg = Path(os.environ.get("XDIVE_TOOL_REGISTRY") or Path.home() / "dev" / "tool-registry") / "tools"
    for name, row in rows.items():
        local = tools_root.root() / name
        if local.is_dir():
            source = local
        elif row.get("from") == "registry":
            source = reg / name
            if not source.is_dir():
                continue
        else:
            source = local
        for pattern in row["files"]:
            assert [p for p in source.glob(pattern) if p.is_file()], f"{name}: {pattern}"


def test_in_a_checkout_the_tools_root_is_the_repo_tools_folder():
    from xdive import tools_root

    assert tools_root.root() == Path(__file__).resolve().parents[1] / "tools"
