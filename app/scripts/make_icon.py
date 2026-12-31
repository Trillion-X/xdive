#!/usr/bin/env python3
"""Generate the checked-in macOS, iOS and watchOS icons from the approved painting, xDive's three cursors in the clouds.

The small mark in the menu bar and inside the app is another picture (xdive-mark.png).

Run on macOS. An optional output path builds only a macOS icon for packaging.
"""

import argparse
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "app/Resources/app-icon.png"
MAC_ICON = ROOT / "app/Resources/AppIcon.icns"
MOBILE_ICON = ROOT / "mobile/Shared/Assets.xcassets/AppIcon.appiconset/AppIcon.png"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", nargs="?", type=Path)
    parser.add_argument("--check", action="store_true", help="fail if checked-in icons need regeneration")
    parser.add_argument("--mobile", action="store_true", help="generate only the shared mobile icon")
    args = parser.parse_args()
    if sum((args.output is not None, args.check, args.mobile)) > 1:
        parser.error("an output path, --check and --mobile are mutually exclusive")

    renderer = ["xcrun", "--sdk", "macosx", "swift", Path(__file__).with_name("draw-the-icon.swift")]
    if args.mobile:
        subprocess.run([*renderer, SOURCE, "-", MOBILE_ICON], check=True)
        return

    with tempfile.TemporaryDirectory(prefix="xdive-icons-") as directory:
        temp = Path(directory)
        iconset = temp / "AppIcon.iconset"
        iconset.mkdir()
        mac = temp / "AppIcon.icns"
        mobile = temp / "AppIcon.png"
        subprocess.run([*renderer, SOURCE, iconset, "-" if args.output else mobile], check=True)
        subprocess.run(["iconutil", "-c", "icns", iconset, "-o", mac], check=True)

        if args.check:
            # Re-encoding by iconutil can vary across OS versions. Compare the
            # bitmap at each size after unpacking instead of the ICNS container.
            decoded = temp / "Generated.iconset"
            checked = temp / "Checked.iconset"
            subprocess.run(["iconutil", "-c", "iconset", mac, "-o", decoded], check=True)
            subprocess.run(["iconutil", "-c", "iconset", MAC_ICON, "-o", checked], check=True)
            pairs = [(decoded / path.name, checked / path.name) for path in iconset.glob("*.png")]
            pairs.append((mobile, MOBILE_ICON))
            subprocess.run([*renderer, "--compare", *(file for pair in pairs for file in pair)], check=True)
        else:
            shutil.copyfile(mac, args.output or MAC_ICON)
            if args.output is None:
                shutil.copyfile(mobile, MOBILE_ICON)


if __name__ == "__main__":
    main()
