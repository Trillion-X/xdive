"""Source builds keep macOS permissions across rebuilds (public #831).

`make app` signs with one stable identity, "xdive Local Signing", kept in its
own keychain by app/scripts/local-identity.sh. The DMG for other Macs never
uses it. `security` is a stub here; nothing touches a real keychain."""

import shutil
import subprocess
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
