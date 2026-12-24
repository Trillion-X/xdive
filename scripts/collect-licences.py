#!/usr/bin/env python3
"""Write the licence of every Rust library that is compiled into xdive to one file.

    collect-licences.py OUT.txt Cargo.toml [Cargo.toml ...]

Most of them (MIT, BSD, Apache) ask that their notice comes with the program. Libraries used only
to build or test are left out. A library without a licence file gets the licence and the authors
it names itself. Stops when one names no licence at all.
"""

import collections
import json
import pathlib
import subprocess
import sys

NAMES = ("licen", "copying", "notice", "unlicense", "copyright")


def libraries(manifest):
    run = [
        "cargo",
        "metadata",
        "--format-version",
        "1",
        "--locked",
        "--filter-platform",
        "aarch64-apple-darwin",
        "--manifest-path",
        manifest,
    ]
    data = json.loads(subprocess.run(run, check=True, capture_output=True, text=True).stdout)
    packages = {package["id"]: package for package in data["packages"]}
    needs = {
        node["id"]: [dep["pkg"] for dep in node["deps"] if any(kind["kind"] is None for kind in dep["dep_kinds"])]
        for node in data["resolve"]["nodes"]
    }
    todo, seen = list(data["workspace_members"]), set()
    while todo:
        one = todo.pop()
        if one not in seen:
            seen.add(one)
            todo += needs[one]
    # Without a source it lies in this repository: it is xdive's own.
    return [packages[one] for one in seen if packages[one]["source"]]


def texts(package):
    folder = pathlib.Path(package["manifest_path"]).parent
    named = {folder / package["license_file"]} if package.get("license_file") else set()
    files = named | {file for file in folder.iterdir() if file.is_file() and file.name.lower().startswith(NAMES)}
    return [
        "\n".join(line.rstrip() for line in file.read_text(errors="replace").strip().splitlines())
        for file in sorted(files)
        if file.is_file()
    ]


def main(out, manifests):
    found = {
        (package["name"], package["version"]): package for manifest in manifests for package in libraries(manifest)
    }
    users, unnamed = collections.OrderedDict(), []
    for (name, version), package in sorted(found.items()):
        said = package.get("license") or ("see its file" if package.get("license_file") else None)
        if not said:
            unnamed.append(f"{name} {version}")
            continue
        own = texts(package) or [
            f"{said}\n\nCopyright (c) " + (", ".join(package["authors"]) or f"the {name} developers")
        ]
        for text in own:
            users.setdefault(text, []).append(f"{name} {version} ({said})")
    if unnamed:
        sys.exit("error: no licence named by " + ", ".join(unnamed))
    rule = "=" * 78
    parts = ["Rust libraries inside xdive, with their licences.\n"]
    parts += [f"{rule}\n" + "\n".join(names) + f"\n{rule}\n\n{text}\n" for text, names in users.items()]
    pathlib.Path(out).parent.mkdir(parents=True, exist_ok=True)
    pathlib.Path(out).write_text("\n".join(parts))
    print(f"    {len(found)} Rust libraries, {len(users)} licence texts")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2:])
