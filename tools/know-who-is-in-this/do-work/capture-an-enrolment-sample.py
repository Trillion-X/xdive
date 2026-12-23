#!/usr/bin/env python3
"""tool:capture-an-enrolment-sample: capture one voice or face sample live from this computer, enrol it, and remove it.

Reads one JSON object on stdin:
  kind        "voice" (microphone, a bounded clip) or "face" (camera, one still)
  name        the person's name, required
  consent     who agreed to be known by their voice or face, and how; refused when empty, before anything runs
  seconds     voice only: clip length, 3 to 60 (default 8)
  device      optional AVFoundation device: a microphone such as ":2" (default ":default") or a camera index such as "0"
  out_dir     a private folder for the sample while it is enrolled; created 0700; required
  voice_prints, face_prints, voice_sessions, models, me   passed to tool:enrol-a-voice-or-face unchanged

Prints one JSON line: the answer of enrol-a-print.py (person, kind, samples, records). The sound or picture is removed
whatever the enrolment answers, so only the print numbers that enrol-a-print.py returns are kept. Capture uses ffmpeg
through AVFoundation on this computer; nothing is sent off the device.
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "read-data"))

import print_files  # noqa: E402
import who_is_in  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
SECONDS_MIN, SECONDS_MAX, SECONDS_DEFAULT = 3, 60, 8
TIMEOUT_SECONDS = 180


def run_ffmpeg(argv):
    return subprocess.run(argv, capture_output=True, text=True, timeout=TIMEOUT_SECONDS)


def capture_argv(kind, out_path, seconds=SECONDS_DEFAULT, device=None):
    """The ffmpeg command for one sample. Voice is a mono 16 kHz WAV of `seconds`; a face is one still frame."""
    base = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "avfoundation"]
    if kind == "voice":
        return base + ["-i", device or ":default", "-t", str(seconds), "-ac", "1", "-ar", "16000", out_path]
    return base + ["-framerate", "30", "-pixel_format", "nv12", "-i", device or "0", "-frames:v", "1", out_path]


def bounded_seconds(value):
    try:
        seconds = int(SECONDS_DEFAULT if value is None else value)
    except (TypeError, ValueError):
        raise who_is_in.Refused("seconds must be a whole number of seconds.") from None
    if not SECONDS_MIN <= seconds <= SECONDS_MAX:
        raise who_is_in.Refused(f"seconds must be from {SECONDS_MIN} to {SECONDS_MAX}.")
    return seconds


def enrol(request, enrol_script, sample_path):
    """Hands the sample to tool:enrol-a-voice-or-face (enrol-a-print.py) and returns its answer. The person's earlier
    prints come from the people-prints folder unless the request brings them."""
    kind = request["kind"]
    body = {
        key: request[key]
        for key in (
            "kind",
            "name",
            "consent",
            "me",
            "voice_prints",
            "face_prints",
            "voice_sessions",
            "models",
            "listening",
            "heard_voice",
        )
        if key in request
    }
    body["file"] = sample_path
    body.setdefault(f"{kind}_prints", print_files.load(kind, request.get("prints_dir")))
    done = subprocess.run(
        [sys.executable, "-I", enrol_script],
        input=json.dumps(body),
        capture_output=True,
        text=True,
        timeout=TIMEOUT_SECONDS,
    )
    lines = [line for line in done.stdout.splitlines() if line.strip()]
    answer = json.loads(lines[-1]) if lines and lines[-1].startswith("{") else {}
    if done.returncode != 0 or "error" in answer:
        raise who_is_in.Refused(answer.get("error") or done.stderr.strip() or "The sample could not be enrolled.")
    return answer


def capture_and_enrol(request, runner=run_ffmpeg, enrol_script=None):
    if enrol_script is None:
        enrol_script = os.path.join(HERE, "enrol-a-print.py")
    kind = request.get("kind")
    who_is_in.kind_of(kind)
    who_is_in.consented(request.get("consent"))
    name = str(request.get("name") or "").strip()
    if not name:
        raise who_is_in.Refused("A name is needed before anything is captured.")
    out_dir = request.get("out_dir")
    if not out_dir:
        raise who_is_in.Refused("out_dir is needed: a private folder for the sample while it is enrolled.")
    seconds = bounded_seconds(request.get("seconds")) if kind == "voice" else None

    os.makedirs(out_dir, mode=0o700, exist_ok=True)
    os.chmod(out_dir, 0o700)
    if shutil.which("ffmpeg") is None and runner is run_ffmpeg:
        raise who_is_in.Refused("ffmpeg is not installed on this computer, so nothing was captured.")
    suffix = ".wav" if kind == "voice" else ".jpg"
    fd, sample_path = tempfile.mkstemp(prefix="enrolment-", suffix=suffix, dir=out_dir)
    os.close(fd)
    try:
        captured = runner(
            capture_argv(kind, sample_path, seconds=seconds or SECONDS_DEFAULT, device=request.get("device"))
        )
        if captured.returncode != 0:
            raise who_is_in.Refused(captured.stderr.strip() or "The capture did not finish.")
        answer = enrol(request, enrol_script, sample_path)
        for record in answer.get("records", []):
            print_files.keep(
                kind,
                {key: value for key, value in record.items() if key not in ("kind", "id")},
                request.get("prints_dir"),
            )
        return answer
    finally:
        if os.path.exists(sample_path):
            os.remove(sample_path)


def main():
    request = json.load(sys.stdin)
    print(json.dumps(capture_and_enrol(request), separators=(",", ":")))


if __name__ == "__main__":
    try:
        main()
    except who_is_in.Refused as refusal:
        print(json.dumps({"error": str(refusal)}))
        sys.exit(3)
