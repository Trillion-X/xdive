"""Build helper for xdive.dmg: the bundled brain, its signature, the notary plan.

Called by scripts/build_dmg.sh; each step is a subcommand so it can be run
and tested on its own:

    python3 scripts/dmg_brain.py fetch  --cache DIR            download + verify the pinned runtime
    python3 scripts/dmg_brain.py stage  --app APP --cache DIR  runtime + pinned brain into APP/Contents/Resources/brain
    python3 scripts/dmg_brain.py sign   --app APP [--identity ID]  sign the brain inside out, then the app
    python3 scripts/dmg_brain.py plan                          which release steps the environment allows
    python3 scripts/dmg_brain.py lock                          regenerate scripts/brain-lock.txt and
                                                               scripts/brain-lock-windows.txt (needs uv)
    python3 scripts/dmg_brain.py leaks  --app APP              fail if the build root or home folder is inside APP
    python  scripts/dmg_brain.py check-lock   --target windows  the Windows lock matches the pins (build-msi.ps1)
    python  scripts/dmg_brain.py check-report --target windows --report FILE
                                                               pip installed exact pins only (build-msi.ps1)

The runtime is a relocatable CPython from python-build-standalone, pinned by
exact release, version and SHA-256 below. The brain's dependencies are the
exact pins in pyproject.toml, installed from scripts/brain-lock.txt with
--require-hashes --no-deps from PyPI only; staging fails if the lock and the
pins differ. Nothing here uploads anything; notarization runs only from
build_dmg.sh and only when its credentials are set.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# ---------------------------------------------------------------- the pin
# Bump deliberately: change all four together (the release's SHA256SUMS has
# the checksum), then rebuild and run scripts/check_dmg.sh.
RUNTIME = {
    "python": "3.13.18",
    "release": "20261124",
    "asset": "cpython-3.13.18+20261124-aarch64-apple-darwin-install_only_stripped.tar.gz",
    "sha256": "296f0903cccda15a5c9d3d8393cd2204718aeffd9b095a00f812d75c7b1c0967",
}
RUNTIME_URL = (
    "https://github.com/astral-sh/python-build-standalone/releases/download/"
    f"{RUNTIME['release']}/{RUNTIME['asset'].replace('+', '%2B')}"
)

LOCK = ROOT / "scripts" / "brain-lock.txt"  # every wheel the brain installs, by SHA-256
# The Windows MSI's brain (clients/windows/packaging/build-msi.ps1): base
# dependencies only, for the python.org embeddable Python's minor version.
WINDOWS_LOCK = ROOT / "scripts" / "brain-lock-windows.txt"
WINDOWS_PY_MINOR = "3.13"
INDEX_URL = "https://pypi.org/simple"
BRAIN_DIR = "Contents/Resources/brain"  # inside xdive.app
PY_REL = "python/bin/python3"  # inside BRAIN_DIR; BrainLaunch.swift uses the same path
PY_MINOR = ".".join(RUNTIME["python"].split(".")[:2])

# Parts of the runtime the brain never uses: GUI toolkits, test suites,
# headers, the static library, installers, and their command-line tools.
PRUNE_STDLIB = [
    "test",
    "idlelib",
    "tkinter",
    "turtledemo",
    "ensurepip",
    "lib2to3",
    "pydoc_data",
    f"config-{PY_MINOR}-darwin",
]
PRUNE_TOP = ["include", "share"]
PRUNE_BIN = re.compile(r"^(idle3.*|pydoc3.*|pip3?.*|2to3.*|python3.*-config)$")
PRUNE_LIB = re.compile(r"^(lib)?(tcl|tk|itcl|thread|Tix|tdbc)\d.*|^pkgconfig$")
PRUNE_SITE = ["pip", "setuptools", "_distutils_hack", "distutils-precedence.pth"]


def log(msg: str) -> None:
    print(f"    {msg}", flush=True)


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


# ---------------------------------------------------------------- fetch
def fetch(cache: Path) -> Path:
    """The pinned runtime tarball, downloaded once into `cache` and verified
    on every use. A mismatch deletes the file and stops the build."""
    cache.mkdir(parents=True, exist_ok=True)
    dest = cache / RUNTIME["asset"]
    if not dest.exists():
        log(f"downloading {RUNTIME['asset']}")
        tmp = dest.with_suffix(".part")
        # macOS curl uses the system trust store (a python.org or pyenv Python
        # may have no CA bundle); https only, redirects to GitHub's CDN allowed.
        subprocess.run(
            [
                "curl",
                "-fsSL",
                "--proto",
                "=https",
                "--proto-redir",
                "=https",
                "--retry",
                "2",
                "-o",
                str(tmp),
                RUNTIME_URL,
            ],
            check=True,
        )
        tmp.rename(dest)
    got = sha256(dest)
    if got != RUNTIME["sha256"]:
        dest.unlink()
        raise SystemExit(f"error: {RUNTIME['asset']} has SHA-256 {got}, expected {RUNTIME['sha256']}; deleted it")
    log(f"runtime CPython {RUNTIME['python']} ({RUNTIME['release']}) sha256 ok")
    return dest


# ---------------------------------------------------------------- pins
def _norm(name: str) -> str:
    return re.sub(r"[-_.]+", "-", name).lower()


# Extras the DMG brain ships with. local-stt: on-device speech (public #115);
# shipped here, hashed in the lock, so nothing installs packages at runtime.
BRAIN_EXTRAS = ("local-stt",)
# What each shipped extra must import in the staged brain (smoke): a broken
# speech engine then fails the build instead of the first on-device request.
EXTRA_IMPORTS = {"local-stt": ("onnxruntime", "onnx_asr", "numpy")}


_OPS = {
    "==": lambda a, b: a == b,
    "!=": lambda a, b: a != b,
    ">=": lambda a, b: a >= b,
    "<=": lambda a, b: a <= b,
    ">": lambda a, b: a > b,
    "<": lambda a, b: a < b,
}


def _for_platform(dep: str, platform: str, py_minor: str, machine: str = "arm64") -> bool:
    """Whether a dependency applies on sys.platform `platform`, platform.machine()
    `machine` and Python `py_minor`. Understood: `sys_platform` and
    `platform_machine` `== / != '...'` and `python_version <op> 'X.Y'` clauses
    joined by `and`; any other marker stops the build rather than guess."""
    if ";" not in dep:
        return True
    ok = True
    for clause in re.split(r"\s+and\s+", dep.split(";", 1)[1].strip()):
        m = re.fullmatch(
            r"(sys_platform|platform_machine|python_version)\s*(==|!=|>=|<=|>|<)\s*['\"]([A-Za-z0-9.]+)['\"]", clause
        )
        if not m or (m.group(1) in ("sys_platform", "platform_machine") and m.group(2) not in ("==", "!=")):
            raise SystemExit(f"error: unsupported marker in dependency {dep!r}")
        key, op, value = m.groups()
        if key == "sys_platform":
            ok &= _OPS[op](platform, value)
        elif key == "platform_machine":
            ok &= _OPS[op](machine, value)
        else:
            ok &= _OPS[op](tuple(map(int, py_minor.split("."))), tuple(map(int, value.split("."))))
    return ok


def pinned(
    pyproject: Path,
    build: bool = False,
    platform: str = "darwin",
    extras: tuple[str, ...] = BRAIN_EXTRAS,
    py_minor: str = PY_MINOR,
    machine: str = "arm64",
) -> dict[str, str]:
    """Exact pins of the brain's runtime dependencies and `extras` (name ->
    version) that apply on sys.platform `platform` with Python `py_minor` (the
    DMG: darwin, its runtime), or with build=True of its build backend
    (build-system.requires)."""
    import tomllib

    data = tomllib.loads(pyproject.read_text(encoding="utf-8"))
    if build:
        deps = data["build-system"]["requires"]
    else:
        optional = data["project"].get("optional-dependencies", {})
        deps = data["project"]["dependencies"] + [d for name in extras for d in optional[name]]
    out = {}
    for d in deps:
        if not _for_platform(d, platform, py_minor, machine):
            continue
        spec = d.split(";")[0].strip()
        m = re.fullmatch(r"([A-Za-z0-9_.\-]+)==([A-Za-z0-9_.+\-]+)", spec)
        if not m:
            raise SystemExit(f"error: dependency {spec!r} is not pinned to an exact version")
        out[_norm(m.group(1))] = m.group(2)
    return out


def parse_lock(text: str) -> dict[str, tuple[str, list[str]]]:
    """A pip hash lock (`name==version \\` then `--hash=sha256:...` lines):
    name -> (version, sha256 hashes)."""
    out: dict[str, tuple[str, list[str]]] = {}
    current = None
    for raw in text.splitlines():
        line = raw.split("#", 1)[0].strip().rstrip("\\").strip()
        if not line:
            continue
        m = re.fullmatch(r"([A-Za-z0-9_.\-]+)==([A-Za-z0-9_.+\-]+)", line)
        if m:
            current = _norm(m.group(1))
            out[current] = (m.group(2), [])
            continue
        h = re.fullmatch(r"--hash=sha256:([0-9a-f]{64})", line)
        if h and current:
            out[current][1].append(h.group(1))
            continue
        raise SystemExit(f"error: unexpected line in {LOCK.name}: {raw!r}")
    return out


def check_lock(lock: dict[str, tuple[str, list[str]]], pins: dict[str, str], name: str = LOCK.name) -> None:
    """The lock holds exactly the pins (same versions), each with a hash."""
    problems = [
        f"{n}: lock {lock[n][0] if n in lock else 'missing'}, pinned {v}"
        for n, v in pins.items()
        if lock.get(n, ("",))[0] != v
    ]
    problems += [f"{n}: in the lock but not pinned" for n in lock if n not in pins]
    problems += [f"{n}: no sha256 hash" for n, (_, hashes) in lock.items() if not hashes]
    if problems:
        raise SystemExit(
            f"error: {name} does not match pyproject.toml (run: python3 scripts/dmg_brain.py lock): "
            + "; ".join(problems)
        )


# Each hash lock: file, uv's --python-platform, sys.platform for the markers,
# the extras it ships, and the Python minor version it installs into.
TARGETS = {
    "macos": (LOCK, "aarch64-apple-darwin", "darwin", BRAIN_EXTRAS, PY_MINOR),
    "windows": (WINDOWS_LOCK, "x86_64-pc-windows-msvc", "win32", (), WINDOWS_PY_MINOR),
}


# platform.machine() of each target: the markers `platform_machine == '...'` read it.
TARGET_MACHINE = {"macos": "arm64", "windows": "AMD64"}


def target_pins(target: str, root: Path = ROOT) -> dict[str, str]:
    """Runtime and build-backend pins for one TARGETS entry."""
    _, _, platform, extras, minor = TARGETS[target]
    pyproject = root / "pyproject.toml"
    machine = TARGET_MACHINE[target]
    return pinned(pyproject, platform=platform, extras=extras, py_minor=minor, machine=machine) | pinned(
        pyproject, build=True, platform=platform, extras=extras, py_minor=minor, machine=machine
    )


def check_target_lock(target: str, root: Path = ROOT) -> dict[str, str]:
    """The target's lock file matches its pins; returns the pins."""
    lock_file = root / TARGETS[target][0].relative_to(ROOT)
    pins = target_pins(target, root)
    check_lock(parse_lock(lock_file.read_text(encoding="utf-8")), pins, lock_file.name)
    return pins


def macos_minimum(root: Path = ROOT) -> str:
    """The app's minimum macOS (LSMinimumSystemVersion in app/Resources/xdive-Info.plist)."""
    return plistlib.loads((root / "app/Resources/xdive-Info.plist").read_bytes())["LSMinimumSystemVersion"]


def write_lock(root: Path = ROOT, target: str = "macos") -> None:
    """Regenerate a hash lock (scripts/brain-lock.txt for the DMG,
    scripts/brain-lock-windows.txt for the MSI) from pyproject.toml's exact pins
    with uv (hashes from PyPI only, no config files, no resolution of extra deps)."""
    lock_path, uv_platform, _, _, minor = TARGETS[target]
    lock_file = root / lock_path.relative_to(ROOT)
    pins = target_pins(target, root)
    work = root / "build" / "dmg" / "lock"
    work.mkdir(parents=True, exist_ok=True)
    req = work / f"in-{target}.txt"
    req.write_text("".join(f"{n}=={v}\n" for n, v in sorted(pins.items())), encoding="utf-8")
    env = dict(os.environ, UV_CONFIG_FILE=os.devnull, UV_NO_CONFIG="1")
    if target == "macos":
        # uv's default macOS target is 12.0, and onnxruntime 1.23.2 has no 12.0 wheel: the DMG lock is for the app's minimum.
        env["MACOSX_DEPLOYMENT_TARGET"] = macos_minimum(root)
    subprocess.run(
        [
            "uv",
            "pip",
            "compile",
            str(req),
            "--generate-hashes",
            "--no-deps",
            "--python-version",
            minor,
            "--python-platform",
            uv_platform,
            "--index-url",
            "https://pypi.org/simple",
            "--no-header",
            "--no-annotate",
            "--quiet",
            "-o",
            str(lock_file),
        ],
        check=True,
        env=env,
    )
    check_lock(parse_lock(lock_file.read_text(encoding="utf-8")), pins, lock_file.name)
    log(f"wrote {lock_file.relative_to(root)} ({len(pins)} packages with hashes)")


def check_report(report: dict, pins: dict[str, str], project: str = "xdive") -> list[dict]:
    """Every distribution pip installed must be an exact pin (or the brain
    itself). Returns name, version and archive hash for the manifest."""
    rows, bad = [], []
    for item in report.get("install", []):
        meta = item["metadata"]
        name, version = _norm(meta["name"]), meta["version"]
        if name == project:
            continue
        if pins.get(name) != version:
            bad.append(f"{name}=={version} (pinned: {pins.get(name, 'not pinned')})")
            continue
        hashes = ((item.get("download_info") or {}).get("archive_info") or {}).get("hashes", {})
        rows.append({"name": name, "version": version, "sha256": hashes.get("sha256", "")})
    if bad:
        raise SystemExit("error: pip resolved packages that are not exact pins in pyproject.toml: " + ", ".join(bad))
    return sorted(rows, key=lambda r: r["name"])


# ---------------------------------------------------------------- stage
def _safe_members(tar: tarfile.TarFile):
    for m in tar.getmembers():
        p = Path(m.name)
        if p.is_absolute() or ".." in p.parts or not p.parts or p.parts[0] != "python":
            raise SystemExit(f"error: unexpected path in runtime tarball: {m.name}")
        yield m


def prune(py: Path) -> None:
    lib = py / "lib"
    stdlib = lib / f"python{PY_MINOR}"
    for name in PRUNE_STDLIB:
        shutil.rmtree(stdlib / name, ignore_errors=True)
    for so in (stdlib / "lib-dynload").glob("_tkinter*.so"):
        so.unlink()
    for name in PRUNE_TOP:
        shutil.rmtree(py / name, ignore_errors=True)
    for f in (py / "bin").iterdir():
        if PRUNE_BIN.match(f.name):
            f.unlink()
    for f in lib.iterdir():
        if PRUNE_LIB.match(f.name):
            shutil.rmtree(f) if f.is_dir() else f.unlink()
    site = stdlib / "site-packages"
    for name in PRUNE_SITE:
        for p in site.glob(name + "*"):
            shutil.rmtree(p) if p.is_dir() else p.unlink()
    for cache in py.rglob("__pycache__"):
        shutil.rmtree(cache, ignore_errors=True)


def strip_install_paths(py: Path) -> None:
    """pip records where a local project came from in direct_url.json (an
    absolute path in this build folder). Remove it and its RECORD line."""
    for direct in py.glob("lib/python*/site-packages/*.dist-info/direct_url.json"):
        record = direct.parent / "RECORD"
        if record.exists():
            keep = [
                ln
                for ln in record.read_text(encoding="utf-8").splitlines(keepends=True)
                if not ln.startswith(f"{direct.parent.name}/direct_url.json,")
            ]
            record.write_text("".join(keep), encoding="utf-8")
        direct.unlink()


def git_head(root: Path) -> str:
    try:
        return subprocess.run(
            ["git", "-C", str(root), "rev-parse", "HEAD"], capture_output=True, text=True, check=True
        ).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return ""


def stage_tools(brain: Path, root: Path = ROOT) -> list[str]:
    """Copy the copied tools the brain imports (src/xdive/brain_tools.json: each tool, and the files of it that the
    brain reads) from the repo's tools/<name>/ into brain/tools/<name>/, where xdive.tools_root looks in the app."""
    rows = json.loads((root / "src" / "xdive" / "brain_tools.json").read_text(encoding="utf-8"))["tools"]
    copied = []
    for name, row in rows.items():
        # Prefer the repo's synced tools/<name>/ copy; fall back to XDIVE_TOOL_REGISTRY when a registry-only tool is not copied locally.
        local_source = root / "tools" / name
        if row.get("from") == "registry" and not local_source.is_dir():
            source = (
                Path(os.environ.get("XDIVE_TOOL_REGISTRY") or Path.home() / "dev" / "tool-registry") / "tools" / name
            )
        else:
            source = local_source
        for pattern in row["files"]:
            matches = sorted(p for p in source.glob(pattern) if p.is_file())
            if not matches:
                raise SystemExit(f"error: brain tool {name} has no file matching {pattern} in {source}")
            for found in matches:
                target = brain / "tools" / name / found.relative_to(source)
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(found, target)
                copied.append(str(target.relative_to(brain)))
    log(f"brain tools: {len(copied)} files from {len(rows)} copied tools")
    return copied


NEURAL_ENGINE = "audio-transcription/do-work/hear-on-the-neural-engine"


def build_neural_engine(brain: Path) -> Path:
    """Build the hearing server (the brain's neural-engine row entry) from its staged Swift source, with this Mac's
    Swift toolchain, into the app at brain/tools/<NEURAL_ENGINE>/hear-on-the-neural-engine. The build folder is removed."""
    pkg = brain / "tools" / NEURAL_ENGINE
    # The build folder lives outside the checkout and the home folder: the compiler writes its build root into the
    # binary (a resource-bundle path), and the app's leak check refuses build paths inside the app.
    # The compiler records each source file's path in the binary, so the package is built from a copy in a temporary
    # folder: the checkout's path and the home folder never reach the binary.
    work = Path(tempfile.mkdtemp(prefix="neural-engine-build-"))
    try:
        src = work / "src"
        shutil.copytree(pkg, src, ignore=shutil.ignore_patterns(".build"))
        subprocess.run(
            ["swift", "build", "-c", "release", "--package-path", str(src), "--scratch-path", str(work / "out")],
            check=True,
            stdout=subprocess.DEVNULL,
        )
        binary = pkg / "hear-on-the-neural-engine"
        shutil.copy2(work / "out" / "release" / "hear-on-the-neural-engine", binary)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    log(f"brain tools: built {binary.relative_to(brain)}")
    return binary


def stage(app: Path, cache: Path, root: Path = ROOT) -> Path:
    tarball = fetch(cache)
    brain = app / BRAIN_DIR
    shutil.rmtree(brain, ignore_errors=True)
    brain.mkdir(parents=True)
    with tarfile.open(tarball) as tar:
        members = list(_safe_members(tar))
        if hasattr(tarfile, "data_filter"):
            tar.extractall(brain, members=members, filter="data")
        else:
            tar.extractall(brain, members=members)  # noqa: S202 (members checked above)
    py = brain / PY_REL
    log(f"runtime unpacked: {subprocess.run([py, '--version'], capture_output=True, text=True).stdout.strip()}")

    work = cache.parent / "pip"
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    report_path = work / "report.json"
    # Build from a clean copy: setuptools writes build/ next to pyproject.toml,
    # and a stale build/lib in the checkout could leak old modules into the brain.
    project = work / "project"
    shutil.copytree(root / "src", project / "src", ignore=shutil.ignore_patterns("__pycache__", "*.pyc", "*.egg-info"))
    for name in ("pyproject.toml", "README.md", "LICENSE"):
        shutil.copy2(root / name, project / name)
    # Dependencies: exactly the wheels in the hash lock (--require-hashes,
    # --no-deps), from PyPI only, with no pip config file or PIP_* variable
    # from this machine. Then the brain itself, offline, built with the
    # setuptools the lock just installed (--no-build-isolation).
    runtime_pins = pinned(root / "pyproject.toml")
    pins = runtime_pins | pinned(root / "pyproject.toml", build=True)
    check_lock(parse_lock(LOCK.read_text(encoding="utf-8")), pins)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("PIP_", "PYTHON"))}
    env.update(PIP_CONFIG_FILE=os.devnull, PIP_NO_INPUT="1", TMPDIR=str(work))  # scratch stays in the build folder
    common = [
        "-I",
        "-m",
        "pip",
        "install",
        "--quiet",
        "--disable-pip-version-check",
        "--no-cache-dir",
        "--no-compile",
        "--no-warn-script-location",
        "--no-deps",
    ]

    def pip(args: list, what: str) -> None:
        out = subprocess.run([py, *args], env=env, cwd=work, capture_output=True, text=True)
        if out.returncode != 0:
            raise SystemExit(f"error: pip could not {what}:\n{out.stdout[-2000:]}{out.stderr[-4000:]}")

    pip(
        common
        + [
            "--require-hashes",
            "--only-binary",
            ":all:",
            "--index-url",
            INDEX_URL,
            "--report",
            str(report_path),
            "-r",
            str(LOCK),
        ],
        "install the locked wheels",
    )
    rows = [
        r for r in check_report(json.loads(report_path.read_text(encoding="utf-8")), pins) if r["name"] in runtime_pins
    ]
    pip(common + ["--no-build-isolation", "--no-index", str(project)], "install the brain")
    pip(["-I", "-m", "pip", "check"], "confirm every dependency is installed")
    log(f"brain installed with {len(rows)} hash-locked dependencies")
    strip_install_paths(brain / "python")

    prune(brain / "python")
    # Byte-compile once at build time. unchecked-hash: the cache stays valid
    # wherever the app is copied, and the brain runs with -B so it never
    # writes inside the signed bundle. -s/-p: the .pyc files record paths
    # relative to the runtime, never this build folder. -B and -f: modules the
    # compiler imports itself would otherwise be cached with full paths first
    # and then skipped as up to date.
    subprocess.run(
        [
            py,
            "-I",
            "-B",
            "-m",
            "compileall",
            "-f",
            "-q",
            "-j",
            "0",
            "--invalidation-mode",
            "unchecked-hash",
            "-s",
            str(brain / "python"),
            "-p",
            "/",
            str(brain / "python" / "lib"),
        ],
        check=True,
        env=env,
        stdout=subprocess.DEVNULL,
    )
    for script in (brain / "python" / "bin").iterdir():
        if script.is_file() and not script.is_symlink() and script.name not in ("python3", f"python{PY_MINOR}"):
            script.unlink()  # console scripts carry this build machine's absolute path

    stage_tools(brain, root)
    build_neural_engine(brain)
    stage_native_engines(app, root)
    manifest = {
        "runtime": dict(RUNTIME, url=RUNTIME_URL),
        "python": PY_REL,
        "xdive": {"version": _project_version(root), "commit": git_head(root)},
        "dependencies": rows,
    }
    (brain / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    shutil.rmtree(work, ignore_errors=True)  # manifest.json keeps what the pip report said
    smoke(py)
    return brain


def _project_version(root: Path) -> str:
    import tomllib

    return tomllib.loads((root / "pyproject.toml").read_text(encoding="utf-8"))["project"]["version"]


def _path_needles(*paths: str) -> list[bytes]:
    """Each path as given and resolved; never "" or "/", which match everything."""
    out: list[bytes] = []
    for path in paths:
        for p in (path, os.path.realpath(path) if path else ""):
            b = p.rstrip("/").encode()
            if len(b) > 1 and b not in out:
                out.append(b)
    return out


def root_needles(root: Path = ROOT) -> list[bytes]:
    """The build root: it may not appear in any shipped file."""
    return _path_needles(str(root))


def home_needles(home: str | None = None) -> list[bytes]:
    """The home folder: it may not appear in any file we build (own_files)."""
    return _path_needles(home if home is not None else os.environ.get("HOME", ""))


def leak_needles(root: Path = ROOT, home: str | None = None) -> list[bytes]:
    """The build root and the home folder, both as given and resolved."""
    return root_needles(root) + [n for n in home_needles(home) if n not in root_needles(root)]


# The brain's own import package inside the bundled runtime's site-packages.
PACKAGE = "xdive"


def _files(top: Path) -> list[Path]:
    return [p for p in top.rglob("*") if p.is_file() and not p.is_symlink()] if top.is_dir() else []


def own_files(app: Path) -> list[Path]:
    """The files we build: everything in the app outside the bundled Python
    runtime (the app binaries, resources, the brain manifest), plus the brain's
    own package and its dist-info inside it. Not the runtime or the prebuilt
    PyPI wheels: those are built on their makers' machines, and on GitHub's
    macOS runners every build has the same home folder, theirs and ours.
    Stops when a group is missing, so a renamed folder cannot empty the check."""
    contents = app / "Contents"
    runtime = app / BRAIN_DIR / "python"
    outside = [p for p in _files(contents) if runtime not in p.parents]
    binaries = [p for p in outside if contents / "MacOS" in p.parents]
    if not runtime.is_dir():
        if not binaries:
            raise SystemExit(f"error: leak check cannot find our own files in {app}: app binaries in Contents/MacOS")
        return outside
    sites = sorted(runtime.glob("lib/python*/site-packages"))
    package = [p for s in sites for p in _files(s / PACKAGE)]
    dist = [p for s in sites for d in sorted(s.glob("xdive-*.dist-info")) for p in _files(d)]
    missing = [
        name
        for name, group in (
            ("app binaries in Contents/MacOS", binaries),
            (f"the brain package {PACKAGE}", package),
            ("its dist-info", dist),
        )
        if not group
    ]
    if missing:
        raise SystemExit(f"error: leak check cannot find our own files in {app}: " + ", ".join(missing))
    return outside + package + dist


def leaks(app: Path, needles: list[bytes], own_needles: list[bytes] | None = None) -> list[str]:
    """Files under `app` that contain any of `needles`, and with `own_needles`,
    files we build (own_files) that contain one of those (relative paths)."""
    own = set(own_files(app)) if own_needles else set()
    found = []
    for p in sorted(app.rglob("*")):
        if p.is_symlink() or not p.is_file():
            continue
        data = p.read_bytes()
        if any(n in data for n in needles) or (p in own and any(n in data for n in own_needles or [])):
            found.append(str(p.relative_to(app)))
    return found


SMOKE_IMPORTS = (
    "sys",
    "xdive.cli",
    "xdive.server",
    "websockets",
    "PIL",
    "mss",
    "objc",
    "Quartz",
    "AppKit",
    "ScreenCaptureKit",
    "mcp",
    "cryptography",
    "pydantic_core",
) + tuple(m for name in BRAIN_EXTRAS for m in EXTRA_IMPORTS[name])


def smoke_code() -> str:
    return (
        f"import {', '.join(SMOKE_IMPORTS)}; "
        "assert sys.prefix.endswith('/brain/python'), sys.prefix; print(sys.version.split()[0])"
    )


def smoke(py: Path) -> None:
    """The staged brain imports everything it needs with no outside Python,
    the shipped extras included."""
    env = {"PATH": "/usr/bin:/bin", "HOME": os.environ.get("HOME", "/")}
    code = smoke_code()
    out = subprocess.run([py, "-I", "-B", "-c", code], capture_output=True, text=True, env=env, cwd="/")
    if out.returncode != 0:
        raise SystemExit(f"error: the staged brain did not import:\n{out.stderr[-2000:]}")
    log(f"smoke import ok (Python {out.stdout.strip()}, no outside interpreter)")


# ---------------------------------------------------------------- sign
MACHO_MAGIC = {b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xfe\xed\xfa\xcf"}


def is_macho(path: Path) -> bool:
    if path.is_symlink() or not path.is_file():
        return False
    with open(path, "rb") as f:
        return f.read(4) in MACHO_MAGIC


def macho_files(brain: Path) -> tuple[list[Path], list[Path]]:
    """(libraries, executables) inside the brain, libraries deepest first:
    codesign wants nested code signed before what loads it."""
    libs, exes = [], []
    for p in sorted(brain.rglob("*"), key=lambda p: (-len(p.parts), str(p))):
        if not is_macho(p):
            continue
        (exes if p.parent.name == "bin" else libs).append(p)
    return libs, exes


def brain_entitlements(adhoc: bool, out_dir: Path) -> Path:
    """The brain's own entitlements. With a Developer ID every library shares
    the team ID, so library validation stays on; an ad-hoc signature has no
    team ID, so the ad-hoc build turns it off for the brain only."""
    base = plistlib.loads((ROOT / "app/Resources/Brain.entitlements").read_bytes())
    if adhoc:
        base["com.apple.security.cs.disable-library-validation"] = True
    out_dir.mkdir(parents=True, exist_ok=True)
    path = out_dir / ("Brain-adhoc.entitlements" if adhoc else "Brain.entitlements")
    path.write_bytes(plistlib.dumps(base))
    return path


def codesign_args(identity: str | None, entitlements: Path | None = None, local: bool = False) -> list[str]:
    """`local`: the self-signed identity of app/scripts/local-identity.sh, which Apple's timestamp server refuses."""
    args = ["codesign", "--force", "--options", "runtime"]
    if identity:
        args += ["--timestamp=none" if local else "--timestamp", "--sign", identity]
    else:
        args += ["--sign", "-"]
    if entitlements:
        args += ["--entitlements", str(entitlements)]
    return args


NATIVE_ENGINE_DYLIBS = (
    ("tools/check-an-action-before-an-ai-takes-it/do-work/rust", "libaction_gate.dylib"),
    ("tools/talk-to-my-ais-by-voice/do-work/rust", "libturn_router.dylib"),
    ("tools/share-cursors-between-people-and-computers/do-work/rust", "libspace_layer_engine.dylib"),
    ("tools/keep-and-wake-ai-sessions-on-this-computer/do-work/rust", "libwake_hearing_engine.dylib"),
    ("tools/addressed-marks/do-work/rust", "libmarks_engine.dylib"),
    ("tools/capture-and-play-live-audio/do-work/rust", "liblive_audio_dsp.dylib"),
    ("tools/know-who-is-in-this/do-work/rust", "libspeaker_attribution.dylib"),
    ("tools/give-each-ai-a-name-and-voice/do-work/rust", "libseat_assigner.dylib"),
    ("tools/actor-rows-from-ai-sessions/do-work/rust", "libactor_discovery.dylib"),
    ("tools/act-on-what-any-device-sees/do-work/rust", "libdevice_vision_engine.dylib"),
    ("tools/capture-the-screen/do-work/rust", "libframe_diff_engine.dylib"),
    ("tools/decide-when-a-person-finished-talking/do-work/rust", "libturn_detector.dylib"),
    ("tools/gate-telemetry-by-privacy/do-work/rust", "libprivacy_telemetry_gate.dylib"),
    ("tools/keep-a-space-board/do-work/rust", "libspace_board_engine.dylib"),
    ("tools/keep-a-step-log/do-work/rust", "libstep_log_engine.dylib"),
    ("tools/operate-a-computer-screen/do-work/rust", "libscreen_ops_gate.dylib"),
    ("tools/person-profile/do-work/rust", "libperson_profile.dylib"),
    ("tools/read-silently-mouthed-words-from-headphone-motion/do-work/rust", "libsilent_speech_engine.dylib"),
    ("tools/read-what-is-on-screen/do-work/rust", "libread_what_is_on_screen.dylib"),
    ("tools/route-model-calls/do-work/rust", "libmodel_router.dylib"),
    ("tools/serve-a-page-on-this-computer-with-a-token/do-work/rust", "libtoken_gated_room.dylib"),
    ("tools/share-live-screens-and-surfaces/do-work/rust", "libsurface_bridge_engine.dylib"),
    ("tools/show-an-ai-as-a-living-face/do-work/rust", "libliving_face_catalog.dylib"),
    ("tools/stop-everything-an-ai-is-doing/do-work/rust", "libstop_ai_engine.dylib"),
    ("tools/voice-local-server/do-work/rust", "libvoice_local_client.dylib"),
)


def _find_onnxruntime_dylib() -> Path | None:
    env_path = os.environ.get("ORT_DYLIB_PATH", "").strip()
    if env_path and Path(env_path).is_file():
        return Path(env_path)
    candidates = [
        Path("/opt/homebrew/lib/libonnxruntime.dylib"),
        Path("/usr/local/lib/libonnxruntime.dylib"),
    ]
    for root_glob in (
        Path("/opt/homebrew/anaconda3/lib"),
        Path.home() / ".xdive" / "lib",
    ):
        if root_glob.is_dir():
            candidates.extend(sorted(root_glob.rglob("libonnxruntime*.dylib")))
    for cand in candidates:
        if cand.is_file():
            return cand
    return None


def stage_native_engines(app: Path, root: Path = ROOT) -> list[str]:
    """Build (when cargo is available) and stage all 9 native arm64 Rust engine dylibs
    (+ libxdive_daemon.dylib + libonnxruntime.dylib) into APP/Contents/Frameworks/ with @rpath
    install names and zero build/home path leaks, plus xdive-daemon into APP/Contents/MacOS/xdive-daemon."""
    build_script = root / "scripts" / "build_native_engines.sh"
    if build_script.is_file() and shutil.which("cargo"):
        cmd = [str(build_script), "--stage", str(app)]
        if os.environ.get("XDIVE_VERIFY_ONLY_NATIVE") == "1":
            cmd.insert(1, "--verify-only")
        subprocess.run(cmd, check=True)
    else:
        frameworks = app / "Contents" / "Frameworks"
        macos = app / "Contents" / "MacOS"
        frameworks.mkdir(parents=True, exist_ok=True)
        macos.mkdir(parents=True, exist_ok=True)
        for rel_dir, lib_name in NATIVE_ENGINE_DYLIBS:
            src = root / rel_dir / "target" / "release" / lib_name
            if not src.is_file():
                raise SystemExit(f"error: missing native engine dylib {src}")
            dst = frameworks / lib_name
            shutil.copy2(src, dst)
            subprocess.run(["install_name_tool", "-id", f"@rpath/{lib_name}", str(dst)], check=True)
        daemon_dylib = root / "crates" / "xdive-daemon" / "target" / "release" / "libxdive_daemon.dylib"
        if daemon_dylib.is_file():
            dst = frameworks / "libxdive_daemon.dylib"
            shutil.copy2(daemon_dylib, dst)
            subprocess.run(["install_name_tool", "-id", "@rpath/libxdive_daemon.dylib", str(dst)], check=True)
        ort_dylib = _find_onnxruntime_dylib()
        if ort_dylib is not None:
            dst = frameworks / "libonnxruntime.dylib"
            shutil.copy2(ort_dylib, dst)
            os.chmod(dst, 0o755)
            subprocess.run(["install_name_tool", "-id", "@rpath/libonnxruntime.dylib", str(dst)], check=False)
        daemon_bin = root / "crates" / "xdive-daemon" / "target" / "release" / "xdive-daemon"
        if daemon_bin.is_file():
            dst = macos / "xdive-daemon"
            shutil.copy2(daemon_bin, dst)
            os.chmod(dst, 0o755)
    staged = sorted(p.name for p in (app / "Contents" / "Frameworks").glob("*.dylib"))
    log(f"native engines staged into Contents/Frameworks: {', '.join(staged)}")
    return staged


def sign(app: Path, identity: str | None, work: Path, local: bool = False) -> None:
    brain = app / BRAIN_DIR
    libs, exes = macho_files(brain)
    frameworks_dir = app / "Contents" / "Frameworks"
    fw_libs = [p for p in sorted(frameworks_dir.rglob("*")) if is_macho(p)] if frameworks_dir.is_dir() else []
    all_libs = libs + fw_libs
    # A local identity has no team ID either, so the brain's libraries cannot share one.
    ents = brain_entitlements(identity is None or local, work)
    for chunk in range(0, len(all_libs), 64):
        subprocess.run(
            codesign_args(identity, local=local) + [str(p) for p in all_libs[chunk : chunk + 64]],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    daemon_bin = app / "Contents" / "MacOS" / "xdive-daemon"
    all_exes = list(exes)
    if daemon_bin.is_file() and is_macho(daemon_bin):
        all_exes.append(daemon_bin)
    if all_exes:
        subprocess.run(
            codesign_args(identity, ents, local) + [str(p) for p in all_exes], check=True, stderr=subprocess.DEVNULL
        )
    app_ents = ROOT / "app/Resources/xdive.entitlements"
    subprocess.run(codesign_args(identity, app_ents, local) + [str(app)], check=True, stderr=subprocess.DEVNULL)
    subprocess.run(["codesign", "--verify", "--strict", "--deep", str(app)], check=True)
    kind = "local identity" if local else "Developer ID" if identity else "ad-hoc"
    log(
        f"signed {len(all_libs)} libraries ({len(fw_libs)} in Frameworks), {len(all_exes)} executables and the app ({kind}, hardened runtime)"
    )


# ---------------------------------------------------------------- plan
def plan(env: dict[str, str]) -> dict:
    """What build_dmg.sh can do with this environment. Never prints values.

    XDIVE_SIGN_ID                 "Developer ID Application: Name (TEAMID)" in the login keychain
    XDIVE_NOTARY_PROFILE          a notarytool keychain profile (xcrun notarytool store-credentials NAME)
    or XDIVE_NOTARY_KEY, XDIVE_NOTARY_KEY_ID, XDIVE_NOTARY_ISSUER
                             an App Store Connect API key file (.p8), its key id and issuer id
    """
    identity = env.get("XDIVE_SIGN_ID", "").strip()
    profile = env.get("XDIVE_NOTARY_PROFILE", "").strip()
    key = [env.get(k, "").strip() for k in ("XDIVE_NOTARY_KEY", "XDIVE_NOTARY_KEY_ID", "XDIVE_NOTARY_ISSUER")]
    notary: list[str] = []
    missing: list[str] = []
    if profile:
        notary = ["--keychain-profile", profile]
    elif all(key):
        notary = ["--key", key[0], "--key-id", key[1], "--issuer", key[2]]
    elif any(key):
        names = ("XDIVE_NOTARY_KEY", "XDIVE_NOTARY_KEY_ID", "XDIVE_NOTARY_ISSUER")
        missing = [n for n, v in zip(names, key) if not v]
    else:
        missing = ["XDIVE_NOTARY_PROFILE (or XDIVE_NOTARY_KEY, XDIVE_NOTARY_KEY_ID, XDIVE_NOTARY_ISSUER)"]
    local = env.get("XDIVE_LOCAL_IDENTITY", "").strip()
    if not identity and local:
        return {
            "mode": "local",
            "identity": local,
            "notary": [],
            "why": "XDIVE_SIGNING=stable: this Mac's own signing identity, so macOS permissions survive rebuilds; "
            "not notarized, for this Mac only",
        }
    if not identity:
        return {
            "mode": "adhoc",
            "identity": "",
            "notary": [],
            "why": "XDIVE_SIGN_ID is not set: ad-hoc signature, notarization skipped",
        }
    if not notary and any(key):
        # Half a notary setup is a mistake, not a choice: stop instead of
        # shipping an un-notarized build that looks like a release.
        return {
            "mode": "error",
            "identity": identity,
            "notary": [],
            "why": "notary key partly set, missing "
            + ", ".join(missing)
            + " (set all three, or XDIVE_NOTARY_PROFILE, or none)",
        }
    if not notary:
        return {
            "mode": "signed",
            "identity": identity,
            "notary": [],
            "why": "missing " + ", ".join(missing) + ": Developer ID signature, notarization skipped",
        }
    return {"mode": "notarize", "identity": identity, "notary": notary, "why": "Developer ID, notarize and staple"}


# ---------------------------------------------------------------- main
def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    f = sub.add_parser("fetch")
    f.add_argument("--cache", type=Path, required=True)
    s = sub.add_parser("stage")
    s.add_argument("--app", type=Path, required=True)
    s.add_argument("--cache", type=Path, required=True)
    sn = sub.add_parser("stage-native")
    sn.add_argument("--app", type=Path, required=True)
    g = sub.add_parser("sign")
    g.add_argument("--app", type=Path, required=True)
    g.add_argument("--identity", default="")
    g.add_argument("--work", type=Path, required=True)
    g.add_argument("--local", action="store_true", help="the identity is this Mac's local one (no timestamp, no team)")
    p = sub.add_parser("plan")
    p.add_argument("--field", choices=["mode", "identity", "notary", "why"])
    sub.add_parser("lock")
    c = sub.add_parser("check-lock")
    c.add_argument("--target", choices=sorted(TARGETS), required=True)
    r = sub.add_parser("check-report")
    r.add_argument("--target", choices=sorted(TARGETS), required=True)
    r.add_argument("--report", type=Path, required=True)
    k = sub.add_parser("leaks")
    k.add_argument("--app", type=Path, required=True)
    a = ap.parse_args(argv)
    for name in ("app", "cache", "work"):
        if getattr(a, name, None) is not None:
            setattr(a, name, getattr(a, name).resolve())
    if a.cmd == "fetch":
        fetch(a.cache)
    elif a.cmd == "stage":
        stage(a.app, a.cache)
    elif a.cmd == "stage-native":
        stage_native_engines(a.app)
    elif a.cmd == "sign":
        sign(a.app, a.identity or None, a.work, a.local)
    elif a.cmd == "lock":
        for target in TARGETS:
            write_lock(target=target)
    elif a.cmd == "check-lock":
        pins = check_target_lock(a.target)
        log(f"{TARGETS[a.target][0].name} matches pyproject.toml ({len(pins)} exact pins, each hashed)")
    elif a.cmd == "check-report":
        rows = check_report(json.loads(a.report.read_text(encoding="utf-8")), target_pins(a.target))
        log(f"pip installed {len(rows)} packages, every one an exact pin")
    elif a.cmd == "leaks":
        found = leaks(a.app, root_needles(), home_needles())
        if found:
            raise SystemExit(
                "error: build paths (the build root, or the home folder in our own files) inside the app:\n  "
                + "\n  ".join(found[:20])
            )
        log("no build paths inside the app (build root in every file, home folder in ours; as given and resolved)")
    else:
        pl = plan(dict(os.environ))
        if a.field == "notary":
            print("\n".join(pl["notary"]))
        elif a.field:
            print(pl[a.field])
        else:
            print(json.dumps({k: v for k, v in pl.items() if k != "notary"}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
