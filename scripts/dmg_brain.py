"""Build helper for xdive.app and xdive.dmg: native engines, signature, leak check, release plan.

Called by scripts/build_dmg.sh; each step is a subcommand so it can be run
and tested on its own:

    python3 scripts/dmg_brain.py stage-native --app APP        the Rust service and engines into APP
    python3 scripts/dmg_brain.py sign   --app APP [--identity ID]  sign the service and libraries, then the app
    python3 scripts/dmg_brain.py plan                          which release steps the environment allows
    python3 scripts/dmg_brain.py leaks  --app APP              fail if the build root or home folder is inside APP

Nothing here uploads anything; notarization runs only from build_dmg.sh and
only when its credentials are set.
"""

from __future__ import annotations

import argparse
import json
import os
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def log(msg: str) -> None:
    print(f"    {msg}", flush=True)


def _path_needles(*paths: str) -> list[bytes]:
    """Each path as given and resolved; never "" or "/", which match everything."""
    out: list[bytes] = []
    for path in paths:
        for p in (path, os.path.realpath(path) if path else ""):
            b = p.rstrip("/").encode()
            if len(b) > 1 and b not in out:
                out.append(b)
    return out


def leak_needles(root: Path = ROOT, home: str | None = None) -> list[bytes]:
    """The build root and the home folder, both as given and resolved: neither may appear in a shipped file."""
    return _path_needles(str(root), home if home is not None else os.environ.get("HOME", ""))


def leaks(app: Path, needles: list[bytes]) -> list[str]:
    """Files under `app` that contain any of `needles` (relative paths)."""
    files = [p for p in sorted(app.rglob("*")) if p.is_file() and not p.is_symlink()]
    if not any(p.parent == app / "Contents" / "MacOS" for p in files):
        raise SystemExit(f"error: leak check cannot find the app binaries in {app}/Contents/MacOS")
    return [str(p.relative_to(app)) for p in files if any(n in p.read_bytes() for n in needles)]


# ---------------------------------------------------------------- sign
MACHO_MAGIC = {b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xfe\xed\xfa\xcf"}


def is_macho(path: Path) -> bool:
    if path.is_symlink() or not path.is_file():
        return False
    with open(path, "rb") as f:
        return f.read(4) in MACHO_MAGIC


def entitlements_for(name: str, no_team: bool, out_dir: Path) -> Path:
    """`app/Resources/NAME.entitlements`. With a Developer ID every library shares
    the team ID, so library validation stays on. Without one there is no team ID and
    macOS refuses the libraries, so it is off for the programs that load some."""
    base = plistlib.loads((ROOT / f"app/Resources/{name}.entitlements").read_bytes())
    if no_team:
        base["com.apple.security.cs.disable-library-validation"] = True
    out_dir.mkdir(parents=True, exist_ok=True)
    path = out_dir / f"{name}.entitlements"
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
    # A framework is signed as a whole, not file by file.
    folder = app / "Contents" / "Frameworks"
    frameworks = sorted(folder.glob("*.framework"))
    libs = frameworks + [p for p in sorted(folder.glob("*")) if is_macho(p)]
    # A local identity has no team ID either, so the libraries cannot share one.
    no_team = not identity or local
    ents = entitlements_for("Brain", no_team, work)
    for chunk in range(0, len(libs), 64):
        subprocess.run(
            codesign_args(identity, local=local) + [str(p) for p in libs[chunk : chunk + 64]],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    programs = [app / "Contents" / "MacOS" / name for name in ("xdive-daemon", "xdive-voice")]
    exes = [p for p in programs if is_macho(p)]
    if exes:
        subprocess.run(
            codesign_args(identity, ents, local) + [str(p) for p in exes], check=True, stderr=subprocess.DEVNULL
        )
    app_ents = entitlements_for("xdive", no_team and bool(frameworks), work)
    subprocess.run(codesign_args(identity, app_ents, local) + [str(app)], check=True, stderr=subprocess.DEVNULL)
    subprocess.run(["codesign", "--verify", "--strict", "--deep", str(app)], check=True)
    kind = "local identity" if local else "Developer ID" if identity else "ad-hoc"
    log(f"signed {len(libs)} libraries, {len(exes)} executables and the app ({kind}, hardened runtime)")


# ---------------------------------------------------------------- plan
def plan(env: dict[str, str]) -> dict:
    """What build_dmg.sh can do with this environment. Never prints values.

    XDIVE_SIGN_ID                 "Developer ID Application: Name (TEAMID)" in the login keychain
    XDIVE_NOTARY_PROFILE          a notarytool keychain profile (xcrun notarytool store-credentials NAME)
    or XDIVE_NOTARY_KEY, XDIVE_NOTARY_KEY_ID, XDIVE_NOTARY_ISSUER
                             an App Store Connect API key file (.p8), its key id and issuer id
    or XDIVE_NOTARY_COMMAND       a program that notarizes the file it is given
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
    elif env.get("XDIVE_NOTARY_COMMAND", "").strip() and not any(key):
        notary = [env["XDIVE_NOTARY_COMMAND"].strip()]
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
    sn = sub.add_parser("stage-native")
    sn.add_argument("--app", type=Path, required=True)
    g = sub.add_parser("sign")
    g.add_argument("--app", type=Path, required=True)
    g.add_argument("--identity", default="")
    g.add_argument("--work", type=Path, required=True)
    g.add_argument("--local", action="store_true", help="the identity is this Mac's local one (no timestamp, no team)")
    p = sub.add_parser("plan")
    p.add_argument("--field", choices=["mode", "identity", "notary", "why"])
    k = sub.add_parser("leaks")
    k.add_argument("--app", type=Path, required=True)
    a = ap.parse_args(argv)
    for name in ("app", "work"):
        if getattr(a, name, None) is not None:
            setattr(a, name, getattr(a, name).resolve())
    if a.cmd == "stage-native":
        stage_native_engines(a.app)
    elif a.cmd == "sign":
        sign(a.app, a.identity or None, a.work, a.local)
    elif a.cmd == "leaks":
        found = leaks(a.app, leak_needles())
        if found:
            raise SystemExit(
                "error: build paths (the build root or the home folder) inside the app:\n  " + "\n  ".join(found[:20])
            )
        log("no build paths inside the app (build root and home folder, as given and resolved)")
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
