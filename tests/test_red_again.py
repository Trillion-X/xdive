"""app/scripts/test.sh with RED_AGAIN=1: what was red in the full run runs again alone.

Runs the real script in a copied app folder with a stand-in `swift` on PATH. The
stand-in prints a prepared full run, and takes --filter the way Swift Testing does:
a regular expression over "Module.Suite/function()/File.swift:LINE:COLUMN"."""

import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

import pytest

SCRIPTS = Path(__file__).resolve().parent.parent / "app" / "scripts"

STAND_IN = """#!{python}
import json, re, sys
from pathlib import Path
here = Path(__file__).parent
with open(here / "asked", "a") as asked:
    print(json.dumps(sys.argv[1:]), file=asked)
plan = json.loads((here / "plan.json").read_text())
if "--skip-build" not in sys.argv:
    print(plan["full"])
    sys.exit(plan["code"])
wanted = sys.argv[sys.argv.index("--filter") + 1]
ran = [test for test in plan["alone"] if re.search(wanted, test[0])]
red = [name for _, name, green in ran if not green]
for _, name, green in ran:
    print(f"✔ Test {{name}} passed after 0.1 seconds." if green else f"✘ Test {{name}} failed after 0.1 seconds with 1 issue.")
print(f"✔ Test run with {{len(ran)}} tests in 1 suite " + ("failed" if red else "passed") + " after 0.1 seconds.")
sys.exit(bool(red))
"""


def red(name: str, issues: int = 1) -> str:
    return f"✘ Test {name} failed after 1.5 seconds with {issues} issue{'s' * (issues > 1)}."


def end(issues: int) -> str:
    return f"✘ Test run with 2624 tests in 227 suites failed after 723.435 seconds with {issues} issues."


class App:
    def __init__(self, folder: Path):
        self.folder, self.bin, self.summary = folder, folder / "bin", folder / "summary.md"
        shutil.copytree(SCRIPTS, folder / "app" / "scripts")
        self.tests = folder / "app" / "Tests" / "AppTests"
        for made in (self.bin, self.tests, folder / "home" / "Library" / "Preferences"):
            made.mkdir(parents=True)
        self.swift(STAND_IN.format(python=sys.executable))
        # The script asks the Mac how many processors it has. This test runs on Linux, too.
        (self.bin / "sysctl").write_text("#!/bin/sh\necho 4\n", encoding="utf-8")
        (self.bin / "sysctl").chmod(0o755)

    def swift(self, text: str) -> None:
        (self.bin / "swift").write_text(text, encoding="utf-8")
        (self.bin / "swift").chmod(0o755)

    def run(self, full: str, alone=(), code: int = 1, args=(), **extra: str) -> subprocess.CompletedProcess:
        (self.bin / "plan.json").write_text(json.dumps({"full": full, "code": code, "alone": alone}))
        env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "HOME": str(self.folder / "home"),
            "GITHUB_STEP_SUMMARY": str(self.summary),
            "RED_AGAIN": "1",
            "CRASH_WAIT": "0",
            **extra,
        }
        script = str(self.folder / "app" / "scripts" / "test.sh")
        return subprocess.run(
            ["sh", script, *args], env=env, capture_output=True, encoding="utf-8", timeout=300, check=False
        )

    def asked(self) -> list[list[str]]:
        return [json.loads(line) for line in (self.bin / "asked").read_text().splitlines()]


@pytest.fixture
def app(tmp_path):
    return App(tmp_path)


def test_red_beside_the_others_and_green_alone_ends_green_and_is_named(app):
    done = app.run(
        "\n".join([red("dispatch()"), red("itWaits()", 2), end(3)]),
        [
            ("App.One/dispatch()/One.swift:3:6", "dispatch()", True),
            ("App.One/dispatchLater()/One.swift:9:6", "dispatchLater()", False),
            ("App.One/nowDispatch()/One.swift:12:6", "nowDispatch()", False),
            ("App.Two/itWaits()/Two.swift:3:6", "itWaits()", True),
        ],
        args=["--parallel"],
    )
    assert done.returncode == 0, done.stdout + done.stderr
    assert end(3) in done.stdout
    said = "Red beside the others, green alone: 2\n\n    dispatch()\n    itWaits()\n"
    assert done.stdout.endswith(said)
    assert said in app.summary.read_text()
    full, *repeats = app.asked()
    assert full[-1] == "--parallel"
    assert len(repeats) == 2
    assert all("--skip-build" in asked and "--parallel" not in asked for asked in repeats)


def test_red_alone_too_stays_red_and_is_named(app):
    done = app.run(
        "\n".join([red("dispatch()"), red("itWaits()"), end(2)]),
        [
            ("App.One/dispatch()/One.swift:3:6", "dispatch()", False),
            ("App.Two/itWaits()/Two.swift:3:6", "itWaits()", True),
        ],
    )
    assert done.returncode == 1
    said = "Red beside the others, green alone: 1\n\n    itWaits()\n\nRed alone too: 1\n\n    dispatch()\n"
    assert done.stdout.endswith(said)
    assert said in app.summary.read_text()


def test_a_repeat_that_runs_no_test_or_only_another_one_is_not_green(app):
    full = "\n".join([red("dispatch()"), end(1)])
    for alone in ([], [("App.One/dispatch(_:)/One.swift:3:6", "dispatch(_:)", True)]):
        done = app.run(full, alone)
        assert done.returncode == 1
        assert "Red alone too: 1\n\n    dispatch()\n" in done.stdout


@pytest.mark.parametrize(
    "full",
    [
        "error: emit-module command failed with exit code 1",
        "\n".join([red("dispatch()"), "error: Exited with unexpected signal code 6"]),
        "\n".join(["error: Exited with unexpected signal code 6", red("dispatch()"), end(1)]),
        "\n".join(["Executed 99 tests, with 1 failure (0 unexpected) in 12.7 seconds", red("dispatch()"), end(1)]),
        "\n".join([red("dispatch()"), end(2)]),
        end(1),
        "\n".join([red('"A name that stands nowhere"'), end(1)]),
        "\n".join([*(red(f"test{n}()") for n in range(41)), end(41)]),
    ],
    ids=[
        "build",
        "crash",
        "crash of the older tests",
        "older tests",
        "too few",
        "no names",
        "unknown name",
        "too many",
    ],
)
def test_it_stays_red_and_nothing_runs_again(app, full):
    done = app.run(full, [("App.One/dispatch()/One.swift:3:6", "dispatch()", True)], code=3)
    assert done.returncode == 3
    assert "Nothing runs again: " in done.stdout
    assert len(app.asked()) == 1


def test_forty_red_ones_still_run_again(app):
    names = [f"test{n}()" for n in range(40)]
    done = app.run(
        "\n".join([*map(red, names), end(40)]), [(f"App.One/{name}/One.swift:3:6", name, True) for name in names]
    )
    assert done.returncode == 0, done.stdout + done.stderr
    assert len(app.asked()) == 41


def test_a_run_that_stands_still_is_ended_and_stays_red(app):
    """The stand-in's child is what `swift test` starts for the tests. It leaves a program of its own behind."""
    (app.bin / "xctest").write_text("echo started\nsleep 60\necho never\n")
    app.swift('#!/bin/sh\necho "$@" >> "$(dirname "$0")/asked"\nsh "$(dirname "$0")/xctest"\n')
    began = time.monotonic()
    done = app.run("", STUCK_AFTER="5")
    assert done.returncode not in (0, None)
    assert "The tests stand still." in done.stdout
    assert "Nothing runs again: " in done.stdout
    assert "never" not in done.stdout.splitlines()
    assert len((app.bin / "asked").read_text().splitlines()) == 1
    assert time.monotonic() - began < 55


def test_names_out_of_real_lines(app):
    """Lines of real runs: a plain name, one with arguments, a display name and a name written with backticks."""
    (app.tests / "Shown.swift").write_text(
        '@Test("ActorHoverGlanceCard expanded message composer renders borderless multi-line + voice tray in light & '
        'dark modes")\n@MainActor\nfunc composerPictures() throws {\n    func helper() {}\n}\n'
        "@Test @MainActor func `a card that turns to the left keeps the face at its arrow`() throws {}\n"
    )
    names = [
        "twoHundredPlaysInAMinute()",
        "aFaceIsDrawnAgainOnlyWhenItLooksDifferent(_:)",
        '"ActorHoverGlanceCard expanded message composer renders borderless multi-line + voice tray in light & dark modes"',
        '"a card that turns to the left keeps the face at its arrow"',
    ]
    full = f"""\
2026-12-30T13:40:19.3220270Z ✘ Test {names[0]} recorded an issue at MomentsTests.swift:636:9: Expectation failed: \
await app.until(10) {{ app.heard("moment:ended").count == 200 }}
2026-12-30T13:47:36.1689070Z ✘ Test {names[0]} failed after 13.543 seconds with 2 issues.
2026-12-30T13:47:36.2645670Z ✘ Suite MomentsTests failed after 358.483 seconds with 3 issues.
􀢄  Test {names[1]} recorded an issue with 1 argument speaks → false at LivingActorAvatarTests.swift:417:9: Expectation \
failed: try await drawn(1, within: 30) == 1
􀢄  Test {names[1]} with 2 test cases failed after 101.084 seconds with 2 issues.
􀢄  Test {names[2]} failed after 2.285 seconds with 2 issues.
􀢄  Test {names[3]} failed after 13.157 seconds with 1 issue.
✘ Test run with 2624 tests in 227 suites failed after 723.435 seconds with 7 issues."""
    done = app.run(
        full,
        [
            ("App.MomentsTests/twoHundredPlaysInAMinute()/MomentsTests.swift:620:6", names[0], True),
            (
                "App.Avatar/aFaceIsDrawnAgainOnlyWhenItLooksDifferent(_:)/A.swift:400:6",
                names[1] + " with 2 test cases",
                True,
            ),
            ("App.Shown/composerPictures()/Shown.swift:1:2", names[2], True),
            ("App.Shown/helper()/Shown.swift:4:2", "helper()", False),
            ("App.Shown/`a card that turns to the left keeps the face at its arrow`()/Shown.swift:6:2", names[3], True),
        ],
    )
    assert done.returncode == 0, done.stdout + done.stderr
    assert done.stdout.endswith("green alone: 4\n\n" + "".join(f"    {name}\n" for name in names))


def test_a_run_that_crashed_says_why_and_where(app):
    reports = app.folder / "home" / "Library" / "Logs" / "DiagnosticReports"
    reports.mkdir(parents=True)
    told = {
        "exception": {"type": "EXC_BREAKPOINT"},
        "asi": {"libswiftCore.dylib": ["Index out of range"]},
        "faultingThread": 1,
        "threads": [
            {"frames": [{"symbol": "resting"}]},
            {"frames": [{"symbol": "putAway()", "sourceFile": "Shelf.swift", "sourceLine": 12}]},
        ],
    }
    (reports / "swiftpm-testing-helper-1.ips").write_text("{}\n" + json.dumps(told))
    done = app.run("◇ Test somethingIsPutAway() started.")
    assert done.returncode == 1
    assert "Index out of range" in done.stdout and "putAway() Shelf.swift:12" in done.stdout
    assert "resting" not in done.stdout


def test_a_run_that_ended_early_without_a_report_says_so(app):
    done = app.run("◇ Test somethingIsPutAway() started.")
    assert done.returncode == 1 and "macOS wrote no crash report." in done.stdout


def test_without_red_again_nothing_changes(app):
    full = "\n".join([red("dispatch()"), end(1)])
    done = app.run(full, code=7, args=["--filter", "One Two"], RED_AGAIN="")
    assert (done.returncode, done.stdout) == (7, full + "\n")
    assert [asked[-2:] for asked in app.asked()] == [["--filter", "One Two"]]
    assert not app.summary.exists()


def test_a_green_run_stays_as_it_is(app):
    done = app.run("✔ Test run with 9 tests in 2 suites passed after 1.5 seconds.", code=0)
    assert (done.returncode, len(app.asked())) == (0, 1)
    assert not app.summary.exists()
