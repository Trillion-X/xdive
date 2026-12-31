"""Runs each test that was red in a full run again alone. test.sh calls it with RED_AGAIN=1, in the app folder.

    red_again.py LOG CODE      LOG is what the full run printed, CODE what it ended with

It ends with 0 only when every red test was found again and passed. Otherwise it ends with CODE."""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

MOST = 40
SECONDS_EACH = "180"
CASES = r"(?: with \d+ test cases?)?"
RED = re.compile(rf'Test (".*?"|`.*?`\(.*?\)|\w+\(.*?\)){CASES} failed after [\d.]+ seconds with (\d+) issue')
END = re.compile(r"Test run with \d+ tests?.* failed after [\d.]+ seconds with (\d+) issue")
# The XCTest ones run in a process of their own before the others, so the last line says nothing about them.
ELSEWHERE = re.compile(r"unexpected signal|Executed \d+ tests?, with [1-9]\d* failure")


def pattern(name: str) -> str | None:
    """What --filter takes for the test printed as `name`. A name in quotes isn't in there, so its function is looked up."""
    functions = {name.split("(")[0].strip("`")}
    if name.startswith('"'):
        shown = name[1:-1]
        written = re.escape(shown.replace("\\", "\\\\").replace('"', '\\"'))
        func = re.compile(rf'@Test\(\s*"{written}".*?\bfunc\s+`?([^`(<]+)|\bfunc\s+`({re.escape(shown)})`', re.S)
        sources = (file.read_text(encoding="utf-8") for file in Path("Tests").rglob("*.swift"))
        functions = {display or raw for source in sources for display, raw in func.findall(source)}
    # A point for every sign: Swift and Python don't escape the same ones.
    plain = sorted(re.sub(r"[^\w ]", ".", function) for function in functions)
    return rf"[./]`?({'|'.join(plain)})`?\(" if plain else None


def green_alone(name: str, wanted: str, log: Path) -> bool:
    env = {**os.environ, "RED_AGAIN": "", "STUCK_AFTER": SECONDS_EACH}
    with log.open("w") as out:
        command = ["sh", "scripts/test.sh", "--skip-build", "--filter", wanted]
        code = subprocess.run(command, stdout=out, stderr=subprocess.STDOUT, env=env, check=False).returncode
    said = log.read_text(encoding="utf-8", errors="replace")
    print(said, flush=True)
    # A filter that finds nothing ends with 0 too.
    return code == 0 and re.search(rf"Test {re.escape(name)}{CASES} passed after", said) is not None


def crash(log: Path, wait: float) -> str:
    """What macOS wrote down about the tests' own crash: why, and what the thread was doing. It writes that some seconds later."""
    reports = Path.home() / "Library" / "Logs" / "DiagnosticReports"
    since, until = log.stat().st_ctime - 60, time.monotonic() + wait
    while True:
        made = [
            f for f in reports.glob("*.ips") if re.search("xctest|testing-helper", f.name) and f.stat().st_mtime > since
        ]
        if made or time.monotonic() > until:
            break
        time.sleep(1)
    if not made:
        return "macOS wrote no crash report."
    try:
        told = json.loads(max(made, key=lambda f: f.stat().st_mtime).read_text(encoding="utf-8").split("\n", 1)[1])
        frames = told["threads"][told["faultingThread"]]["frames"][:30]
        why = json.dumps({key: told.get(key) for key in ("exception", "termination", "asi")})
    except (ValueError, KeyError, IndexError, TypeError) as wrong:
        return f"The crash report can't be read: {wrong!r}"
    where = (f"    {f.get('symbol', '?')} {f.get('sourceFile', '')}:{f.get('sourceLine', '')}" for f in frames)
    return "\n".join([f"It crashed: {why}", *where])


def main(log: Path, code: int) -> int:
    said = log.read_text(encoding="utf-8", errors="replace")
    red, end = RED.findall(said), END.findall(said)
    tests = {name: pattern(name) for name, _ in red}
    why = None
    if not end:
        why = "the run never came to its end. " + crash(log, float(os.environ.get("CRASH_WAIT", "30")))
    elif ELSEWHERE.search(said):
        why = "something was red that isn't a Swift Testing test, or a part of the run crashed."
    elif sum(int(issues) for _, issues in red) != sum(map(int, end)):
        why = "the red tests that can be read don't add up to the issues in the last line."
    elif None in tests.values():
        why = "no function was found for " + ", ".join(name for name in tests if not tests[name])
    elif len(tests) > MOST:
        why = f"{len(tests)} tests were red, more than {MOST}."
    elif not tests:
        why = "no red test has a name."
    if why:
        print(f"\nNothing runs again: {why}", flush=True)
        return code

    print(f"\nRed in the full run: {len(tests)}. Each runs again alone.\n", flush=True)
    print("".join(f"    {name}\n" for name in tests), flush=True)
    green = [name for name, wanted in tests.items() if green_alone(name, wanted, log.with_name("alone.log"))]
    still = [name for name in tests if name not in green]
    parts = [("Red beside the others, green alone", green), ("Red alone too", still)]
    text = "".join(
        f"\n{what}: {len(names)}\n\n" + "".join(f"    {n}\n" for n in names) for what, names in parts if names
    )
    print(text, end="", flush=True)
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a", encoding="utf-8") as page:
            page.write(text)
    return code if still else 0


if __name__ == "__main__":
    sys.exit(main(Path(sys.argv[1]), int(sys.argv[2])))
