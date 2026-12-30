"""Source builds keep macOS permissions across rebuilds (public #831).

`make app` signs with one stable identity, "xdive Local Signing", kept in its
own keychain by app/scripts/local-identity.sh. The DMG for other Macs never
uses it. `security` is a stub here; nothing touches a real keychain."""

import hashlib
import json
import plistlib
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
BUNDLE = ROOT / "app" / "scripts" / "bundle.sh"
IDENTITY = ROOT / "app" / "scripts" / "local-identity.sh"
if not BUNDLE.exists():
    pytest.skip("app/ not present", allow_module_level=True)
if not shutil.which("sh"):
    pytest.skip("needs sh", allow_module_level=True)

SIGNING_SCRIPTS = (
    "app/scripts/local-identity.sh",
    "app/scripts/bundle.sh",
    "scripts/build_dmg.sh",
    "scripts/stage-local-app.sh",
    "scripts/install.sh",
    "scripts/check_dmg.sh",
    "scripts/dmg_brain.py",
    "Makefile",
)


def test_one_file_owns_the_identity_and_no_old_one_is_left():
    for name in SIGNING_SCRIPTS:
        text = (ROOT / name).read_text(encoding="utf-8")
        assert "freefall" not in text.lower(), name
        if name != "app/scripts/local-identity.sh":
            assert "signing.keychain-db" not in text and "find-identity" not in text, name


def test_the_release_workflow_sets_the_names_the_build_reads():
    workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
    helper = (ROOT / "scripts/dmg_brain.py").read_text(encoding="utf-8")
    for name in ("XDIVE_SIGN_ID", "XDIVE_NOTARY_KEY", "XDIVE_NOTARY_KEY_ID", "XDIVE_NOTARY_ISSUER"):
        assert name in workflow and f'"{name}"' in helper


def test_another_keychain_is_never_used_instead(tmp_path):
    """The keychain exists without its identity: stop, and put the search list back."""
    kcs = tmp_path / "Library" / "Keychains"
    support = tmp_path / "Library" / "Application Support" / "xdive"
    kcs.mkdir(parents=True)
    support.mkdir(parents=True)
    (kcs / "xdive-signing.keychain-db").touch()
    (kcs / "other-signing.keychain-db").touch()
    (support / "signing-keychain.pass").write_text("x", encoding="utf-8")
    fake = tmp_path / "security"
    fake.write_text(
        '#!/bin/sh\necho "$@" >> "$HOME/calls"\n[ "$*" = "list-keychains -d user" ] && echo \'    "/a b/login.keychain-db"\'\nexit 0\n',
        encoding="utf-8",
    )
    fake.chmod(0o755)
    done = subprocess.run(
        ["sh", "-c", 'set -eu; . "$1"; use_local_identity; echo reached', "sh", str(IDENTITY)],
        env={"PATH": f"{tmp_path}:/usr/bin:/bin", "HOME": str(tmp_path)},
        capture_output=True,
        text=True,
    )
    calls = (tmp_path / "calls").read_text(encoding="utf-8")
    assert done.returncode == 1 and "reached" not in done.stdout and "xdive Local Signing" in done.stderr
    assert "other-signing" not in calls and "create-keychain" not in calls
    assert calls.splitlines()[-1] == "list-keychains -d user -s /a b/login.keychain-db"


def test_a_bad_signing_mode_is_refused_before_anything_runs(tmp_path):
    fake = tmp_path / "security"
    fake.write_text('#!/bin/sh\ntouch "$0.ran"\n', encoding="utf-8")
    fake.chmod(0o755)
    done = subprocess.run(
        ["sh", str(BUNDLE)],
        env={"PATH": f"{tmp_path}:/usr/bin:/bin", "HOME": str(tmp_path), "XDIVE_SIGNING": "bogus"},
        capture_output=True,
        text=True,
    )
    assert done.returncode == 2 and "XDIVE_SIGNING must be adhoc or stable" in done.stderr
    assert not (tmp_path / "security.ran").exists()


def make_dry(target: str) -> str:
    if not shutil.which("make"):
        pytest.skip("needs make")
    return subprocess.run(["make", "-n", target], cwd=ROOT, capture_output=True, text=True, check=True).stdout


def test_make_app_is_stable_and_make_app_adhoc_undoes_it():
    assert "XDIVE_SIGNING=stable scripts/install.sh" in make_dry("app")
    assert "XDIVE_SIGNING=stable scripts/install.sh --debug" in make_dry("app-debug")
    assert "XDIVE_SIGNING=adhoc scripts/install.sh" in make_dry("app-adhoc")
    assert "forget_local_identity" in make_dry("forget-signing")


def test_a_source_install_defaults_to_stable_and_the_dmg_never_does():
    install = (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
    assert 'XDIVE_SIGNING="${XDIVE_SIGNING:-stable}" "$ROOT/scripts/build_dmg.sh" --app' in install
    dmg = (ROOT / "scripts" / "build_dmg.sh").read_text(encoding="utf-8")
    assert 'XDIVE_SIGNING=adhoc "$ROOT/app/scripts/bundle.sh"' in dmg
    # A bare bundle.sh stays ad hoc: only make app and install.sh ask for stable.
    assert 'SIGNING="${XDIVE_SIGNING:-adhoc}"' in BUNDLE.read_text(encoding="utf-8")


def test_the_build_output_says_what_it_did_and_how_to_undo_it():
    text = BUNDLE.read_text(encoding="utf-8")
    assert 'echo "    signing: $SIGNED_WITH."' in text
    assert "Undo: make app-adhoc" in text
    assert "Remove the local identity: make forget-signing" in text
    assert "signing: ad hoc. Each rebuild drops macOS permissions" in text


def prepare_voice_runtime(root, library):
    """Use the demo library for both downloads so the build works offline."""
    scripts = root / "scripts"
    scripts.mkdir()
    shutil.copy(ROOT / "scripts/stage_voice_runtime.py", scripts)
    licences = root / "app/licences"
    licences.mkdir()
    shutil.copy(ROOT / "app/licences/LiteRT.txt", licences)
    cache = root / "Library/Caches/xdive-voice-runtime"
    cache.mkdir(parents=True)
    lock = "voice-runtime.lock.json"
    rows = json.loads((ROOT / "scripts" / lock).read_text())
    for row in rows:
        archive = cache / Path(row["url"]).name
        with zipfile.ZipFile(archive, "w") as package:
            package.write(library, row["member"])
        row["sha256"] = hashlib.sha256(archive.read_bytes()).hexdigest()
        row["library_sha256"] = hashlib.sha256(library.read_bytes()).hexdigest()
    (scripts / lock).write_text(json.dumps(rows))


@pytest.mark.skipif(sys.platform != "darwin" or shutil.which("swiftc") is None, reason="needs Swift on a Mac")
def test_a_package_framework_ships_signed_with_its_licence_and_the_app_starts(tmp_path):
    """WebRTC comes as a framework. macOS refuses to start the app when the framework is missing, when the
    app does not look for it, or when the two signatures have no team ID and no exception."""
    app = tmp_path / "app"
    shutil.copytree(ROOT / "app" / "scripts", app / "scripts")
    shutil.copytree(ROOT / "app" / "Resources", app / "Resources")
    mark = Path("Sources/XdiveRoomKit/Resources/xdive-mark.png")  # the icon is drawn from it
    (app / mark).parent.mkdir(parents=True)
    shutil.copy(ROOT / "app" / mark, app / mark)
    out = tmp_path / "scratch" / "arm64-apple-macosx" / "release"
    version = out / "Demo.framework" / "Versions" / "A"
    version.mkdir(parents=True)
    (version / "Headers").mkdir()
    (version / "Resources").mkdir()
    info = {"CFBundleExecutable": "Demo", "CFBundleIdentifier": "test.demo", "CFBundlePackageType": "FMWK"}
    (version / "Resources" / "Info.plist").write_bytes(plistlib.dumps(info))
    licence = tmp_path / "scratch" / "checkouts" / "Demo"
    licence.mkdir(parents=True)
    (licence / "LICENSE.md").write_text("BSD", encoding="utf-8")

    def run(*args: object) -> str:
        done = subprocess.run([str(a) for a in args], cwd=app, env=env, capture_output=True, text=True)
        assert done.returncode == 0, done.stderr
        return done.stdout

    env = {"PATH": "/usr/bin:/bin:/usr/sbin:/usr/libexec", "HOME": str(tmp_path)}
    (tmp_path / "lib.swift").write_text('public func demo() -> String { "framework loaded" }', encoding="utf-8")
    (tmp_path / "main.swift").write_text("import Demo\nprint(demo())", encoding="utf-8")
    name = "@rpath/Demo.framework/Demo"
    run("swiftc", "-emit-library", "-emit-module", "-module-name", "Demo", tmp_path / "lib.swift",
        "-emit-module-path", tmp_path / "Demo.swiftmodule", "-o", version / "Demo",
        "-Xlinker", "-install_name", "-Xlinker", name)  # fmt: skip
    prepare_voice_runtime(tmp_path, version / "Demo")
    (out / "Demo.framework" / "Versions" / "Current").symlink_to("A")
    for link in ("Demo", "Headers", "Resources"):
        (out / "Demo.framework" / link).symlink_to(f"Versions/Current/{link}")
    for other in ("FixtureApp", "xdive-client"):
        shutil.copy("/usr/bin/true", out / other)

    fake = tmp_path / "bin" / "swift"
    fake.parent.mkdir()
    # Links the app with the linker flags bundle.sh asks for, as `swift build` does.
    fake.write_text(
        f"""#!/bin/sh
case "$*" in
  *--show-bin-path*) echo "{out}" ;;
  *"--product XdiveApp"*)
    link=""
    while [ $# -gt 0 ]; do [ "$1" = -Xlinker ] && link="$link -Xlinker $2" && shift; shift; done
    swiftc "{tmp_path}/main.swift" -I "{tmp_path}" "{version}/Demo" -o "{out}/XdiveApp" $link ;;
esac
""",
        encoding="utf-8",
    )
    fake.chmod(0o755)
    env["PATH"] = f"{fake.parent}:{env['PATH']}"
    env["XDIVE_SWIFT_SCRATCH"] = str(tmp_path / "scratch")
    run("sh", "scripts/bundle.sh")

    built = app / "build" / "xdive.app" / "Contents"
    assert (built / "Resources/licences/LiteRT.txt").read_bytes() == (ROOT / "app/licences/LiteRT.txt").read_bytes()
    shutil.rmtree(out)
    assert run(built / "MacOS" / "xdive").strip() == "framework loaded"
    assert (built / "Resources" / "licences" / "Demo" / "LICENSE.md").read_text(encoding="utf-8") == "BSD"
    assert not (built / "Frameworks" / "Demo.framework" / "Headers").exists()

    # The download is signed again at the end, by dmg_brain.py.
    helper = ROOT / "scripts" / "dmg_brain.py"
    run("python3", helper, "sign", "--app", built.parent, "--identity", "", "--work", tmp_path / "work")
    assert run(built / "MacOS" / "xdive").strip() == "framework loaded"
